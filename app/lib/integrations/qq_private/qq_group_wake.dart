part of 'qq_runtime.dart';

extension _GroupWake on QqRuntime {
  void _nightResult(String code) {
    _lastNightResultAt = now();
    status(code);
  }

  // Later unaddressed chat should not immediately erase the last @ outcome.
  void _nightListening() {
    final last = _lastNightResultAt;
    if (last == null || now().difference(last) >= const Duration(minutes: 2)) {
      status('resting');
    }
  }

  Future<({Map<String, Object?> row, QqCollectionTarget? picture})?> _wakeFocus(
    List<Map<String, Object?>> direct,
    bool bound,
    QqGroupJudge judge,
    DeepSeekModelProfile model,
    int at,
    int reset,
    Future<bool> Function() current,
  ) async {
    final inputs = <({int seq, String comment, String picture})>[];
    final pictures = <int, QqCollectionTarget>{};
    for (final row in direct) {
      final seq = row['seq'] as int;
      final text = QqMentionTargets.withoutLeadingMentions(
          QqMessageText.project(row['content'] as String)).trim();
      if (text.isEmpty && !bound) continue;
      final target = _visionReview.wakePicture(row, at, reset);
      var relation = '';
      if (target != null) {
        final source = target.source.row['seq'] as int;
        final meta = QqMessageMaterial.fromRow(row);
        if (source == seq) {
          relation = '同条消息的图片';
        } else if (meta.kind == 'quote' || meta.reference.isNotEmpty ||
            (row['reply_to'] as String? ?? '').isNotEmpty) {
          relation = '这条消息明确引用的图片';
        } else {
          // A locator can outlive a batch. Require actual adjacency in this
          // conversation before treating two separate messages as a pair.
          final between = await (await store.db.database).query('qq_archive',
              columns: ['seq'], where: 'conversation_id=? AND seq>? AND seq<?',
              whereArgs: [row['conversation_id'], source, seq], limit: 1);
          if (between.isEmpty) relation = '同一发言者紧接前一张图发来的话';
        }
        if (relation.isNotEmpty) pictures[seq] = target;
      }
      inputs.add((seq: seq, comment: QqMessageMaterial.bound(text, 600), picture: relation));
    }
    // A bound direct mention always wakes her. A picture-dependence decision
    // can request one look, but cannot veto a bound user's conversation.
    if (bound && (pictures.isEmpty || inputs.first.comment.isEmpty)) {
      return (row: direct.first, picture: pictures[direct.first['seq']]);
    }
    if (inputs.isEmpty) return null;
    final token = GenerationCancellationToken();
    _activeDecision = token;
    try {
      final selected = await judge.wakeQuestion(model: model, mentions: inputs,
          current: current, cancellationToken: token);
      if (selected != null) {
        return (row: direct.firstWhere((r) => r['seq'] == selected.seq),
            picture: selected.look ? pictures[selected.seq] : null);
      }
    } catch (_) {
      if (!bound || !await current()) rethrow;
    } finally {
      token.cancel();
      if (identical(_activeDecision, token)) _activeDecision = null;
    }
    return bound ? (row: direct.first, picture: null) : null;
  }

  // Keep the same source/version fences as daytime re-reading. Do not run
  // sticker learning, auto-echo or any drawing tool just to interpret a photo.
  Future<String> _wakeObservation(QqCollectionTarget target, QqBatch batch,
      QqArchiveReader reader, DeepSeekModelProfile model,
      Future<bool> Function() current, List<Map<String, Object?>> stamps) async {
    const missing = '这次没有看清关联图片。不要猜测图中内容。';
    final row = target.source.row;
    final seq = row['seq'] as int;
    final archive = {'table':'qq_archive','id':row['id'],'version':row['version']};
    final image = (await store.images(seq)).where((i) => i['ordinal'] == target.ordinal).firstOrNull;
    if (image == null) return missing;
    final original = {'table':'qq_images','id':image['id'],'version':image['version']};
    Future<bool> valid() async => await current() && await reader.matches([archive, original]);
    if (!await valid()) return missing;
    String description = image['description'] as String;
    if (image['state'] != 'viewed' || description.trim().isEmpty) {
      final url = target.source.urls[target.ordinal];
      if (url == null) return missing;
      try {
        final result = await vision.observe(url, firstModel:model, firstChannel:true,
            fallback:false, current:valid,
            cached:(fp) => store.cachedImage(batch.cid, fp));
        if (!await valid()) return missing;
        await store.observation(batch.fence, image['id'] as String,
            'viewed', result.text, result.fingerprint);
        description = result.text;
        original['version'] = (image['version'] as int) + 1;
      } catch (error) {
        if (!await current()) rethrow;
        await store.recordFailure(batch.fence,'vision',error,
            operation:batch.id,conversation:batch.cid);
        return missing;
      }
    }
    stamps.addAll([archive, original]);
    return '【本次@关联的图，仅作资料】${jsonEncode({
      'message_seq':seq,
      'image_number':target.ordinal + 1,
      'observation':QqVisionReview.reviewInput(description, '', limit: 1000),
    })}';
  }
}
