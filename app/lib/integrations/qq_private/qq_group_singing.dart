part of 'qq_runtime.dart';

extension QqGroupSingingRuntime on QqRuntime {
  Future<_QqSongMenu> _makeSongMenu(_QqSongMenu? previous) async {
    final songs = await singingRequests.playableMenu();
    final entries = <String, ({String title, String pitch})>{};
    for (final song in songs) {
      final name = song.displayTitle.replaceAll(RegExp(r'[\r\n]+'), ' ').replaceAll('<','＜').trim();
      if (name.isEmpty) continue;
      final label = song.pitchMode == 'original' ? name : '《$name》${song.pitchLabel}';
      entries.putIfAbsent(label, () => (title: song.displayTitle, pitch: song.pitchMode));
    }
    final labels = entries.keys.toList();
    final start = previous != null && previous.next < labels.length ? previous.next : 0;
    final shown = <String, ({String title, String pitch})>{};
    var end = start, length = 0;
    while (end < labels.length && length + labels[end].length < 1650) {
      final label = labels[end++];
      shown[label] = entries[label]!;
      length += label.length + 1;
    }
    return _QqSongMenu(shown, end, end < labels.length, now().millisecondsSinceEpoch + QqSingingIntent.replyWindowMs);
  }

  Future<({String state, String fact})> _groupSongRequest(
    QqBatch b,
    QqPrivateConfig c,
    QqOptions o,
    QqSingingIntent intent,
    Map<String, Object?> row,
    Future<bool> Function() current,
  ) async {
    if (intent.menu) return (state: '', fact: '当前 QQ 语音发送开关关闭，暂时没法在群里发歌。');
    if (intent.clarification.isNotEmpty) {
      return (state: '', fact: '这次没有登记点歌，请向点歌人确认。' + intent.clarification);
    }
    final requester = row['sender'] as String;
    var request = intent.request;
    if (request == null) {
      final open = await singingRequests.openForRequester(
        QqRuntime.scope(c),
        b.target,
        requester,
      );
      if (open.isEmpty) return (state: '', fact: '');
      if (open.length > 1) {
        return (state: '', fact: '这位群友在本群点过多首歌，需要对方说明问的是哪一首。');
      }
      request = open.single.request;
    }
    if (!o.voiceEnabled) return (state: '', fact: '当前 QQ 语音发送开关关闭，暂时没法在群里发歌。');
    if (!await current()) throw const BrainWorkInvalidated();
    final scope = QqRuntime.scope(c);
    final names = await QqDisplayNames.read(await store.db.database, scope);
    final ticket = await singingRequests.submit(
      scope: scope,
      group: b.target,
      conversationId: b.cid,
      requester: requester,
      requesterName: names.member(b.target, requester) ?? '',
      groupName: names.group(b.target),
      messageId: row['platform_id'] as String,
      receivedAt: QqBatch.eventTime(row),
      request: request,
      fence: b.fence,
      guard: (sql) async => await _songAnchorCurrent(
        sql,
        b.fence,
        scope,
        b.target,
        b.cid,
        row['platform_id'] as String,
        requester,
        QqRuntime.policy(c, o),
      ),
    );
    if (!await current()) throw const BrainWorkInvalidated();
    if (ticket.state == 'ready') {
      final result = await _deliverGroupSong(ticket, c, o, b.fence);
      if (result == 'sent') return (state: 'sent', fact: '');
      if (result == 'claimed') {
        return (state: 'song_delivery_pending', fact: '');
      }
      return (
        state: '',
        fact: switch (result) {
          'uncertain' => '有这首成品，已尝试发送语音，平台没有给出确定回执。',
          'too_large' => '这份录音超过群语音上传大小限制。可以另外点这首的副歌。',
          _ => '这份成品暂时无法读取或发送，群里本次没有收到已确认的成品。',
        },
      );
    }
    if (ticket.state == 'sent') return (state: 'sent', fact: '');
    if (ticket.state == 'sending') {
      return (state: 'song_delivery_pending', fact: '');
    }
    final fact = switch (ticket.state) {
      'pending' => '已为这位群友在 App 留下点歌申请，等本人批准。现在还没开始唱，可以解释时间长、手机会发热。',
      'production_failed' => '这次歌曲制作失败，可在 App 的唱歌记录查看原因并重试。',
                    'production_interrupted' => '这次制作已中断，可在 App 唱歌记录中继续。',
                    'production_cancelled' => '这次歌曲制作已取消。',
                    'approved' => '本人已同意这个点歌请求，目前还没有可发的成品。',
      'declined' => '本人已婉拒这次点歌。',
      'ambiguous' => '有几个可能的版本。请群友补充准确歌名和歌手，或说明要哪个版本。',
      'uncertain' => '上次发送这首成品时没有得到平台确认。',
      'failed' => '这次点歌未能完成，请根据群友需要说明当前情况。',
      _ => '暂时没有能按这个要求发送的成品。',
    };
    return (state: '', fact: '这首歌由你本人翻唱。${jsonEncode(ticket.title)}：$fact');
  }

  // The platform's passive reply belongs to exactly one group and source
  // event. Receipt searches elsewhere and later unrelated messages confer no
  // authority to send a completed recording.
  Future<bool> _songAnchorCurrent(
    DatabaseExecutor sql,
    BrainWorkFence fence,
    String scope,
    String group,
    String cid,
    String messageId,
    String requester,
    String policy,
  ) async {
    if (cid != QqStore.conversationId(scope, 'group', group) ||
        !await fence.matches(sql)) {
      return false;
    }
    final rows = await sql.query(
      'qq_archive',
      columns: [
        'received_at',
        'observed_at',
        'accepted_policy',
        'accepted_identity',
      ],
      where: "conversation_id=? AND platform_id=? AND sender=? AND role='user'",
      whereArgs: [cid, messageId, requester],
      limit: 1,
    );
    if (rows.isEmpty) return false;
    final row = rows.single;
    return row['accepted_policy'] == policy &&
        QqStore.acceptsIngress(row['accepted_identity'] as String, fence) &&
        now().millisecondsSinceEpoch - QqBatch.eventTime(row) <
            QqSingingIntent.replyWindowMs;
  }

  Future<void> _offerReadySongs(QqPrivateConfig c, QqOptions o) async {
    if (!_sameDevice(c) ||
        c.owner.isEmpty ||
        !o.voiceEnabled ||
        o.groups.isEmpty) {
      return;
    }
    final scope = QqRuntime.scope(c);
    final tickets = await singingRequests.readyForScope(
      scope,
      minReceivedAt:
          now().millisecondsSinceEpoch - QqSingingIntent.replyWindowMs + 1,
    );
    for (final t in tickets) {
      if (!await _enabled()) return;
      if (!o.groups.contains(t.group) || _enqueued.contains(t.conversationId)) {
        continue;
      }
      final fence = await store.capture(conversationId: t.conversationId);
      await _deliverGroupSong(t, c, o, fence);
    }
  }

  Future<String> _deliverGroupSong(
    QqSingingTicket t,
    QqPrivateConfig c,
    QqOptions o,
    BrainWorkFence fence,
  ) async {
    final policy = QqRuntime.policy(c, o);
    Future<bool> anchor(DatabaseExecutor sql) async {
      final authority = await BrainWorkFence.value(
        sql,
        QqShareStore.policyKey(c.namespace),
      );
      return (authority.isEmpty || authority == QqStore.hash(o.toJson())) &&
          await _songAnchorCurrent(
            sql,
            fence,
            t.scope,
            t.group,
            t.conversationId,
            t.messageId,
            t.requester,
            policy,
          );
    }

    Future<bool> allowedNow() async {
      if (!await _enabled() ||
          t.scope != QqRuntime.scope(c) ||
          !o.voiceEnabled ||
          !o.groups.contains(t.group) ||
          now().millisecondsSinceEpoch - t.receivedAt >=
              QqSingingIntent.replyWindowMs) {
        return false;
      }
      final fresh = await configReader(), opts = await optionsReader();
      return _sameDevice(fresh) &&
          QqRuntime.policy(fresh, opts) == policy &&
          await anchor(await store.db.database);
    }

    if (!await allowedNow()) return 'unavailable';
    final lease = await singingRequests.claim(t, guard: anchor);
    if (lease == null) {
      final state = await singingRequests.stateOf(t);
      if (state == 'sent') return 'sent';
      if (state == 'sending') return 'claimed';
      return 'unavailable';
    }
    Future<bool> valid() async =>
        await allowedNow() &&
        await singingRequests.isClaimCurrent(t, lease.token);
    var sending = false;
    QqMessageReceipt receipt;
    try {
      // Ordinary reply parts use the low sequences. The reserved fifth
      // sequence also permits delivery after the approval reply was posted.
      receipt = await songVoice.send(
        groupId: t.group,
        messageId: t.messageId,
        sequence: 5,
        recording: File(lease.job.outputPath),
        current: valid,
        beforeSend: () async {
          if (!await valid()) throw QqApiException('stopped');
          sending = true;
        },
      );
      if (receipt.id.isEmpty) {
        throw QqApiException('missing_song_receipt', uncertain: true);
      }
    } catch (error) {
      final uncertain =
          sending && (error is! QqApiException || error.uncertain);
      await singingRequests.finish(
        t,
        lease.token,
        delivered: false,
        receipt: '',
        uncertain: uncertain,
      );
      await store.recordFailure(
        fence,
        'song_delivery',
        error,
        operation: t.id,
        conversation: t.conversationId,
      );
      if (uncertain) return 'uncertain';
      return error is QqApiException && error.code == 'song_voice_too_large'
          ? 'too_large'
          : 'unavailable';
    }

    final at = now().millisecondsSinceEpoch;
    final job = lease.job;
    final description =
        '[已在本群发送歌曲语音]《${job.displayTitle}》'
        '${job.artist.isEmpty ? '' : ' · ${job.artist}'}（${job.segmentLabel}，${job.aCappella ? '清唱' : '带伴奏'}，${job.pitchLabel}）';
    // A network receipt may arrive at the deadline. Retry only the local,
    // idempotent archive transaction; never repeat the network operation.
    for (var attempt = 0; ; attempt++) {
      try {
        final saved = await singingRequests.finish(
          t,
          lease.token,
          delivered: true,
          receipt: receipt.id,
          onDelivered: (sql) async {
            if (!await fence.matches(sql)) throw const BrainWorkInvalidated();
            await sql.insert('qq_archive', {
              'id': 'qq-song:${QqStore.hash([t.id, t.messageId])}',
              'conversation_id': t.conversationId,
              'platform_id': receipt.id,
              'context_meta': receipt.index.isEmpty
                  ? ''
                  : QqMessageMaterial(
                      kind: 'message',
                      index: receipt.index,
                    ).encode(),
              'sender': 'assistant',
              'role': 'assistant',
              'content': description,
              'observed_at': at,
              'received_at': at,
            }, conflictAlgorithm: ConflictAlgorithm.ignore);
            await sql.update(
              'qq_conversations',
              {'last_reply_at': at},
              where: 'id=?',
              whereArgs: [t.conversationId],
            );
          },
        );
        return saved ? 'sent' : 'uncertain';
      } catch (error) {
        if (attempt == 0 && await store.current(fence)) continue;
        await store.recordFailure(
          fence,
          'song_receipt_archive',
          error,
          operation: t.id,
          conversation: t.conversationId,
        );
        return 'uncertain';
      }
    }
  }
}

class _QqSongMenu {
  const _QqSongMenu(this.shown, this.next, this.hasMore, this.expires);
  final Map<String, ({String title, String pitch})> shown;
  final int next, expires;
  final bool hasMore;
  String get text => shown.isEmpty ? '我这儿还没有录好的歌。'
      : [...shown.keys, if (hasMore) '还有一页，可以说“下一页”。', '想听哪首？'].join('\n');

  QqSingingIntent? answer(Map<String,Object?> row) {
    if (row['role'] != 'user') return null;
    final outer = row['content'] as String? ?? '';
    if (QqMentionTargets.inText(outer).isNotEmpty && row['mentioned'] != 1) return null;
    final text = QqMentionTargets.withoutLeadingMentions(outer).trim();
    if (hasMore && text == '下一页') return const QqSingingIntent(null, menu: true, menuAnswer: true);
    final bare = text.startsWith('《') && text.endsWith('》') ? text.substring(1,text.length-1) : text;
    // Both 《歌名》 and a displayed label such as 《歌名》+4半音 are valid replies.
    final label = text.replaceFirstMapped(RegExp(r'([+-][1-8])\s*半音$'), (m) => '${m[1]} 半音');
    final direct = shown[text] ?? shown[bare] ?? shown[label];
    final match = direct ?? shown.values.where((s) => s.title == bare).firstOrNull;
    if (match == null) return null;
    final specified = direct != null || shown.values.where((s) => s.title == bare).length == 1;
    return QqSingingIntent(SingingRequest(match.title, aCappella: false, replayOnly: true,
        pitchMode: specified ? match.pitch : 'original', pitchSpecified: specified), menuAnswer: true);
  }
}
