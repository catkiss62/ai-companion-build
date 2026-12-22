part of 'video_records.dart';

/// Conversation notes keep their message revisions and the selected share.
extension VideoDialogueNotes on VideoRecords {
  static Future<List<Map>> _liveNotes(DatabaseExecutor sql, Map header) async {
    final notes = <Map>[];
    final stored = header['dialogue_notes'];
    if (stored is! List) return notes;
    for (final note in stored.whereType<Map>().take(16)) {
      if (note['id'] is! String ||
          note['text'] is! String ||
          note['at'] is! int ||
          (note['text'] as String).trim().isEmpty)
        continue;
      final sources = note['sources'];
      if (sources is! List || sources.length < 2 || sources.length > 3)
        continue;
      var valid = true;
      for (final raw in sources) {
        final stamp = ConversationSourceStamp.fromJson(raw);
        if (stamp == null || !await stamp.matches(sql)) {
          valid = false;
          break;
        }
      }
      if (valid) notes.add(note);
    }
    return notes;
  }

  static Future<({String key, Map<String, dynamic> row})?> _target(
    DatabaseExecutor sql,
    String id,
    String scope,
  ) async {
    if (id.isEmpty) return null;
    final key = '${VideoRecords.headers}$id';
    final raw = await VideoRecords._setting(sql, key);
    if (raw != null) {
      final row = VideoRecords._map(raw);
      return row == null ? null : (key: key, row: row);
    }
    final pending = VideoRecords._map(
      await VideoRecords._setting(sql, VideoRecords.current),
    );
    return pending != null && pending['id'] == id && pending['scope'] == scope
        ? (key: VideoRecords.current, row: pending)
        : null;
  }

  Future<List<String>> dialogueNotes(String id) async {
    final sql = await db.database;
    final header = VideoRecords._map(
      await VideoRecords._setting(sql, '${VideoRecords.headers}$id'),
    );
    if (header == null) return [];
    return [for (final n in await _liveNotes(sql, header)) n['text'] as String];
  }

  Future<Map<String, dynamic>?> captureDiscussion(
    String userId,
    String replyId,
  ) async => (await db.database).transaction((txn) async {
    final thread = VideoRecords._map(
      await VideoRecords._setting(txn, VideoRecords._thread),
    );
    if (thread == null || thread['scope'] != await _scope(txn)) return null;
    final bindings = (thread['bindings'] as List? ?? const []).whereType<Map>();
    if (bindings.isEmpty) return null;
    final turn = await ConversationSourceStore.captureMaterial(txn, userId);
    final reply = await ConversationSourceStore.captureMaterial(txn, replyId);
    if (turn?.source.mayGrow != true ||
        reply?.source.isOrdinary != true ||
        reply!.source.userMessageId != userId)
      return null;
    final at = turn!.message.createdAt.millisecondsSinceEpoch;
    final reset =
        int.tryParse(
          await VideoRecords._setting(txn, 'conversation_context_reset_at') ??
              '',
        ) ??
        0;
    if (at < reset) return null;
    final previous = (await txn.rawQuery(
      "SELECT id, role FROM messages WHERE role IN ('user','assistant') AND created_at < ? AND created_at >= ? ORDER BY created_at DESC, rowid DESC LIMIT 1",
      [at, at - const Duration(hours: 2).inMilliseconds],
    )).firstOrNull;
    final direct = bindings
        .where(
          (b) =>
              b['message'] == replyId &&
              b['hash'] == reply.source.stamp.contentHash,
        )
        .lastOrNull;
    final parent = bindings
        .where(
          (b) =>
              previous?['role'] == 'assistant' &&
              b['message'] == previous?['id'] &&
              (b['at'] as int) >= reset,
        )
        .lastOrNull;
    if (direct == null && parent == null) return null;
    final id = (direct ?? parent)!['id'] as String;
    final target = await _target(txn, id, thread['scope'] as String);
    if (target == null) return null;
    final header = target.row;
    final prior = parent?['id'] == id
        ? await ConversationSourceStore.captureMaterial(
            txn,
            parent!['message'] as String,
          )
        : null;
    final usablePrior =
        prior != null &&
        prior.source.isOrdinary &&
        prior.source.stamp.contentHash == parent?['hash'];
    if (direct == null &&
        (!usablePrior ||
            await VideoRecords._newerShare(txn, {
              'id': id,
              'at': parent!['at'],
              'scope': thread['scope'],
            }, through: at)))
      return null;
    return {
      'id': id,
      'scope': thread['scope'],
      'title': header['title'],
      'reset': reset,
      'direct': direct != null,
      'user': turn.source.toJson(),
      'reply': reply.source.toJson(),
      if (usablePrior) 'parent': prior.source.toJson(),
      if (usablePrior) 'previous': prior.message.content,
      'user_correction_only':
          !reply.source.mayGrow ||
          (direct == null && usablePrior && !prior.source.mayGrow),
      'notes': [
        for (final n in await _liveNotes(txn, header))
          if (n['kind'] != 'visual_review') {'id': n['id'], 'text': n['text']},
      ],
    };
  });

  static bool _isUserAssertion(String message, String quote) {
    if (quote.isEmpty || quote.length > 240) return false;
    // Check every sentence touched by one continuous source span. Neither a
    // question suffix nor an attribution prefix may be cropped out by the model.
    final sentences = RegExp(r'[^。！？!?\n]+[。！？!?]?').allMatches(message).toList();
    for (final hit in quote.allMatches(message)) {
      var valid = true, evidence = false;
      for (final sentence in sentences) {
        if (sentence.end <= hit.start || sentence.start >= hit.end) continue;
        final start = hit.start > sentence.start ? hit.start : sentence.start;
        final end = hit.end < sentence.end ? hit.end : sentence.end;
        if (message.substring(start, end).trim().isEmpty) continue;
        evidence = true;
        final whole = sentence[0]!.trim();
        final suffix = message.substring(end, sentence.end);
        final prefix = message.substring(sentence.start, end);
        final claim = prefix.split(
          RegExp(r'[，,；;](?=\s*(?:其实|我看到|我看见|我确认|实际上))'),
        ).last;
        if (RegExp(r'[?？]|是不是|有没有|会不会|能不能|是什么|是谁|在哪[里儿]|(?:吗|么|对吧|对不对)[。！!]?\s*$')
                .hasMatch(whole) ||
            RegExp(r'^\s*[，,；;]?\s*(?:这|那|以上)?(?:都|只|也)?(?:是)?(?:听说|据说|转述|我猜|我估计|(?:群友|群员|网友|朋友|别人|有人|你|他|她)(?:刚才)?说)')
                .hasMatch(suffix) ||
            RegExp(r'听说|据说|转述|(?:群里|群友|群员|网友|朋友|有人|别人|你)(?:有人|刚才)?(?:说|猜|觉得)|可能是|也许是|我猜|我估计|好像是|[他她](?:猜|觉得)')
                .hasMatch(claim)) {
          valid = false;
          break;
        }
        // “她说” on its own could be hearsay. A time or an explicit
        // on-screen speaker before that line establishes in-video dialogue.
        for (final speech in RegExp(r'[他她](?:刚才)?(?:也)?说').allMatches(claim)) {
          final before = claim.substring(0, speech.start);
          if (videoPositionsMs(before).isEmpty &&
              !RegExp(r'片[中内里]|视频[中里]|画面[里中]|角色|台词').hasMatch(before)) {
            valid = false;
            break;
          }
        }
        if (!valid) break;
      }
      if (valid && evidence) return true;
    }
    return false;
  }

  /// The live reply writer calls this only after receiving a result from fresh
  /// source frames. A chat extraction proposal cannot set this provenance.
  static Future<void> linkReview(
    DatabaseExecutor txn,
    String videoId,
    String replyId,
    int at,
    String scope, {
    required int timeMs,
    required String observation,
    required bool recognized,
  }) async {
    final seen = observation.trim();
    if (timeMs < 0 ||
        seen.isEmpty ||
        (await VideoRecords._setting(txn, AppDatabase.videoRestoreScopeKey) ??
                '') !=
            scope)
      return;
    final thread = VideoRecords._map(
      await VideoRecords._setting(txn, VideoRecords._thread),
    );
    final reply = await ConversationSourceStore.captureMaterial(txn, replyId);
    if (reply == null ||
        !reply.source.isOrdinary ||
        reply.source.userMessageId == null ||
        thread?['scope'] != scope ||
        !((thread?['bindings'] as List?) ?? const []).whereType<Map>().any(
          (b) =>
              b['id'] == videoId &&
              b['message'] == replyId &&
              b['hash'] == reply.source.stamp.contentHash,
        ))
      return;
    final user = await ConversationSourceStore.captureMessage(
      txn,
      reply.source.userMessageId!,
    );
    final target = await _target(txn, videoId, scope);
    if (target == null || user == null) return;
    final old = await _liveNotes(txn, target.row);
    final id = 'review:$replyId';
    final time = _timeLabel(timeMs);
    final detail = seen.length > 800 ? seen.substring(0, 800) : seen;
    final label = recognized ? '画面已核实' : '未能辨认';
    final text = '$label · $time · $detail';
    if (old.any(
      (n) => n['id'] == id || n['kind'] == 'visual_review' && n['text'] == text,
    ))
      return;
    old.add({
      'id': id,
      'at': at,
      'text': text,
      'kind': 'visual_review',
      'origin': recognized ? 'visual_verified' : 'visual_unclear',
      'time_ms': timeMs,
      'sources': [user.toJson(), reply.source.stamp.toJson()],
    });
    await VideoRecords._put(txn, target.key, {
      ...target.row,
      'dialogue_notes': _recentNotes(old),
    });
  }

  static String _timeLabel(int ms) {
    final seconds = ms ~/ 1000;
    final clock =
        '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
    final millis = ms % 1000;
    return millis == 0 ? clock : '$clock.${millis.toString().padLeft(3, '0')}';
  }

  static List<Map> _recentNotes(List<Map> notes) {
    notes.sort((a, b) => (a['at'] as int).compareTo(b['at'] as int));
    return notes.reversed.take(16).toList().reversed.toList();
  }

  Future<void> saveDiscussion(
    Object? proposal,
    Object? capture, {
    bool continuationOnly = false,
  }) async {
    if (proposal is! Map ||
        capture is! Map ||
        proposal['video_id'] != capture['id'])
      return;
    final correction = proposal['kind'] == 'correction' && !continuationOnly;
    if (capture['user_correction_only'] == true && !correction) return;
    final note = proposal['text'], quote = proposal['user_quote'];
    if (quote is! String || quote.trim().isEmpty) return;
    if (!continuationOnly &&
        ((!correction &&
                (note is! String ||
                    note.trim().length < 4 ||
                    note.length > 240)) ||
            (quote.trim().length < 2 && proposal['kind'] != 'confirmation') ||
            !const {
              'explanation',
              'confirmation',
              'correction',
              'shared_memory',
              'preference',
            }.contains(proposal['kind'])))
      return;
    final user = QualifiedConversationSource.fromJson(capture['user']),
        reply = QualifiedConversationSource.fromJson(capture['reply']);
    final prior = QualifiedConversationSource.fromJson(capture['parent']);
    if (user == null || reply == null || reply.userMessageId != user.stamp.id)
      return;
    await (await db.database).transaction((txn) async {
      if (!await BrainWorkFence.workAllowed(txn) ||
          capture['scope'] != await _scope(txn) ||
          capture['reset'] !=
              (int.tryParse(
                    await VideoRecords._setting(
                          txn,
                          'conversation_context_reset_at',
                        ) ??
                        '',
                  ) ??
                  0))
        return;
      final id = capture['id'] as String;
      final target = await _target(txn, id, capture['scope'] as String);
      if (target == null ||
          !await user.matches(txn) ||
          !await reply.matches(txn))
        return;
      final key = target.key, header = target.row;
      final turn = await ConversationSourceStore.captureMaterial(
        txn,
        user.stamp.id,
      );
      if (turn == null || !turn.message.content.contains(quote.trim())) return;
      if (!continuationOnly &&
          ((correction && quote.trim().length < 3) ||
              !_isUserAssertion(turn.message.content, quote.trim())))
        return;
      final stamps = [user.stamp, reply.stamp];
      if (continuationOnly ||
          capture['direct'] != true ||
          proposal['kind'] == 'confirmation' ||
          proposal['previous_quote'] != null) {
        final excerpt = proposal['previous_quote'];
        if (prior == null ||
            (!prior.mayGrow && !correction) ||
            excerpt is! String ||
            excerpt.trim().length < 4 ||
            !(capture['previous'] as String).contains(excerpt.trim()) ||
            !await prior.matches(txn))
          return;
        stamps.add(prior.stamp);
      }
      final at = reply.stamp.observedAt.millisecondsSinceEpoch;
      Future<void> extendBinding() async {
        if (capture['direct'] != true) {
          await VideoRecords.linkTurn(
            txn,
            id,
            reply.stamp.id,
            at,
            discussionOnly: true,
          );
        }
      }

      if (continuationOnly) {
        await extendBinding();
        return;
      }
      // For a correction, the user owns the evidence. Never store answers,
      // guesses or a model's paraphrase as though a frame had been inspected.
      final timeQuote = proposal['time_quote'];
      // One message owns one note even when it connects two distant shots.
      // Derive times only from verified user words, never the model's summary.
      final quoted = videoPositionsMs(quote);
      final verifiedTimes = quoted.isNotEmpty
              ? quoted
              : timeQuote is String &&
                      timeQuote.isNotEmpty &&
                      timeQuote.length <= 240 &&
                      turn.message.content.contains(timeQuote)
                  ? videoPositionsMs(timeQuote)
                  : const <int>[];
      if (verifiedTimes.any((ms) => !VideoRecords._hasPosition(header, ms))) return;
      final positions = verifiedTimes.take(2).toList();
      final text = [
        if (correction) '用户补充',
        if (positions.isNotEmpty) positions.map(_timeLabel).join('、'),
        if (correction) quote.trim() else (note as String).trim(),
      ].join(' · ');
      final old = await _liveNotes(txn, header);
      if (old.any((n) => n['id'] == reply.stamp.id)) return;
      final superseded =
          (header['superseded_notes'] is List
                  ? (header['superseded_notes'] as List).whereType<String>()
                  : const <String>[])
              .toList();
      if (superseded.contains(reply.stamp.id)) return;
      final replaced = proposal['replaces'];
      final capturedNotes = (capture['notes'] as List).whereType<Map>();
      if (proposal['kind'] == 'correction' &&
          capturedNotes.isNotEmpty &&
          (replaced is! String || replaced.isEmpty) &&
          proposal['correction_scope'] != 'conversation_only')
        return;
      if (replaced is String && replaced.isNotEmpty) {
        if (!(capture['notes'] as List).any((n) => n['id'] == replaced) ||
            !old.any((n) => n['id'] == replaced && (n['at'] as int) <= at))
          return;
        old.removeWhere((n) => n['id'] == replaced);
        superseded.add(replaced);
      }
      await extendBinding();
      if (old.any((n) => n['text'] == text)) {
        if (replaced is! String || replaced.isEmpty) return;
      } else {
        old.add({
          'id': reply.stamp.id,
          'at': at,
          'text': text,
          'kind': proposal['kind'],
          if (correction) 'origin': 'user',
          if (positions.isNotEmpty) 'time_ms': positions.first,
          if (positions.length > 1) 'times_ms': positions,
          if (correction) 'user_quote': quote.trim(),
          'sources': [for (final stamp in stamps) stamp.toJson()],
        });
      }
      await VideoRecords._put(txn, key, {
        ...header,
        if (superseded.isNotEmpty)
          'superseded_notes': superseded.reversed
              .take(32)
              .toList()
              .reversed
              .toList(),
        'dialogue_notes': _recentNotes(old),
      });
    });
  }
}
