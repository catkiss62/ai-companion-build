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
        reply?.source.mayGrow != true ||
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
    final header = VideoRecords._map(
      await VideoRecords._setting(txn, '${VideoRecords.headers}$id'),
    );
    if (header == null) return null;
    final prior = parent?['id'] == id
        ? await ConversationSourceStore.captureMaterial(
            txn,
            parent!['message'] as String,
          )
        : null;
    final usablePrior =
        prior != null &&
        prior.source.mayGrow &&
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
      'notes': [
        for (final n in await _liveNotes(txn, header))
          {'id': n['id'], 'text': n['text']},
      ],
    };
  });

  Future<void> saveDiscussion(Object? proposal, Object? capture) async {
    if (proposal is! Map ||
        capture is! Map ||
        proposal['video_id'] != capture['id'])
      return;
    final note = proposal['text'], quote = proposal['user_quote'];
    if (note is! String ||
        note.trim().length < 4 ||
        note.length > 240 ||
        quote is! String ||
        quote.trim().length < 2 ||
        !const {
          'explanation',
          'confirmation',
          'correction',
          'shared_memory',
          'preference',
        }.contains(proposal['kind']))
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
      final key = '${VideoRecords.headers}$id';
      final header = VideoRecords._map(await VideoRecords._setting(txn, key));
      if (header == null ||
          !await user.matches(txn) ||
          !await reply.matches(txn))
        return;
      final turn = await ConversationSourceStore.captureMaterial(
        txn,
        user.stamp.id,
      );
      if (turn == null || !turn.message.content.contains(quote.trim())) return;
      final stamps = [user.stamp, reply.stamp];
      if (capture['direct'] != true ||
          proposal['kind'] == 'confirmation' ||
          proposal['previous_quote'] != null) {
        final excerpt = proposal['previous_quote'];
        if (prior == null ||
            excerpt is! String ||
            excerpt.trim().length < 4 ||
            !(capture['previous'] as String).contains(excerpt.trim()) ||
            !await prior.matches(txn))
          return;
        stamps.add(prior.stamp);
      }
      final at = reply.stamp.observedAt.millisecondsSinceEpoch;
      final old = await _liveNotes(txn, header);
      if (old.any((n) => n['id'] == reply.stamp.id || n['text'] == note.trim()))
        return;
      final superseded =
          (header['superseded_notes'] is List
                  ? (header['superseded_notes'] as List).whereType<String>()
                  : const <String>[])
              .toList();
      if (superseded.contains(reply.stamp.id)) return;
      final replaced = proposal['replaces'];
      if (replaced is String && replaced.isNotEmpty) {
        if (!(capture['notes'] as List).any((n) => n['id'] == replaced) ||
            !old.any((n) => n['id'] == replaced && (n['at'] as int) <= at))
          return;
        old.removeWhere((n) => n['id'] == replaced);
        superseded.add(replaced);
      }
      old.add({
        'id': reply.stamp.id,
        'at': at,
        'text': note.trim(),
        'kind': proposal['kind'],
        'sources': [for (final stamp in stamps) stamp.toJson()],
      });
      old.sort((a, b) => (a['at'] as int).compareTo(b['at'] as int));
      await VideoRecords._put(txn, key, {
        ...header,
        if (superseded.isNotEmpty)
          'superseded_notes': superseded.reversed
              .take(32)
              .toList()
              .reversed
              .toList(),
        'dialogue_notes': old.reversed.take(16).toList().reversed.toList(),
      });
    });
  }
}
