part of 'qq_runtime.dart';

extension QqGroupSingingRuntime on QqRuntime {
  Future<_QqSongMenu> _makeSongMenu(_QqSongMenu? previous,int through) async {
    final songs=await singingRequests.playableMenu();
    final start=previous!=null && previous.next<songs.length ? previous.next : 0;
    final shown=<SingingJob>[], labels=<String>[];
    var end=start, length=0;
    while(end<songs.length) {
      final song=songs[end];
      final label=['${shown.length+1}. 《${song.displayTitle}》',if(song.artist.isNotEmpty)song.artist,
        if(song.aCappella)'清唱',if(song.pitchMode!='original')song.pitchLabel,
        if(song.segmentMode!='full')song.segmentLabel].join(' · ').replaceAll(RegExp(r'[\r\n]+'),' ').replaceAll('<','＜');
      if(length+label.length>1650 && shown.isNotEmpty)break;
      end++;
      if(label.length>1650)continue;
      shown.add(song); labels.add(label); length+=label.length+1;
    }
    return _QqSongMenu(shown,labels,end,end<songs.length,through,
      now().millisecondsSinceEpoch+QqSingingIntent.replyWindowMs);
  }

  Future<({String state, String fact})> _groupSongRequest(
    QqBatch b,
    QqPrivateConfig c,
    QqOptions o,
    QqSingingIntent intent,
    Map<String, Object?> row,
    Future<bool> Function() current,
    _QqSongMenu? menu,
  ) async {
    if (intent.menu) return (state: '', fact: '当前 QQ 语音发送开关关闭，暂时没法在群里发歌。');
    if (intent.localCancel) return (state:'',fact:'这条点歌没有提交。');
    final requester = row['sender'] as String;
    final scope = QqRuntime.scope(c);
    if (!intent.status && !intent.cancel &&
        !await QqSingingRequests.stillRequested(await store.db.database,row)) {
      return (state:'context_invalidated',fact:'');
    }
    var request = intent.request;
    var jobId=intent.jobId,attempt=intent.attempt;
    if (intent.status || intent.changesOrder || request==null && intent.resend) {
      final prior = await singingRequests.latestFor(scope,b.target,row);
      if (!await current()) throw const BrainWorkInvalidated();
      if (prior==null && !intent.menuAnswer && !QqSingingIntent.namesSongContext(row)) {
        return (state:'',fact:'');
      }
      if (intent.status) {
        // No submit, anchor refresh, reissue, or conversion of TTS to a receipt.
        return (state:'',fact:switch(prior?.state){
          'sent' when prior!.receipt.isNotEmpty => '这首歌的语音已经收到平台发送回执了。',
          'pending'=>'这首歌还在等本人批准，暂时没开始唱。',
          'approved'=>'已经同意制作了，还没有能发的录音。',
          'ready'=>'录音已准备好，还没有发送回执。',
          'sending'||'uncertain'=>'这首歌还没有确定的送达回执，我先不重复发。',
          'withdrawn'=>'这次点歌已经撤销了。',
          _=>'我这里没有这次歌曲的发送回执。',
        });
      }
      if (intent.cancel) {
        if (prior==null) return (state:'',fact:'没有找到你在本群可撤回的点歌。');
        final stopped=await singingRequests.withdraw(prior,row['seq'] as int);
        return (state:'',fact:stopped?'这次点歌已撤回，不再发这首。':'没有新的歌曲投递。已提交的消息无法保证撤回。');
      }
      if (intent.replace || intent.originalPitch) {
        if (intent.originalPitch && request==null) {
          final preceding=await (await store.db.database).query('qq_archive',
              where:"conversation_id=? AND role='user' AND sender=? AND seq<? AND accepted_policy=? AND accepted_identity=?",
              whereArgs:[b.cid,requester,row['seq'],row['accepted_policy'],row['accepted_identity']],orderBy:'seq DESC',limit:1);
          final previous=preceding.firstOrNull;
          var original=prior?.request;
          if(original==null && previous!=null &&
              now().millisecondsSinceEpoch-QqBatch.eventTime(previous)<QqSingingIntent.replyWindowMs){
            final direct=QqSingingIntent.fromRow(previous);
            final selection=direct ?? (menu!=null && menu.expires>now().millisecondsSinceEpoch
                ? menu.answer(previous) : null);
            if(selection!=null && !selection.alias)original=selection.request;
          }
          if(original!=null)request=QqSingingIntent.asOriginal(original);
        }
        if (prior!=null && (intent.replace || request!=null &&
            request.sourceLink==prior.request.sourceLink && SongTitleMatch.normalize(request.title)==SongTitleMatch.normalize(prior.request.title))) {
          await singingRequests.withdraw(prior,row['seq'] as int);
        }
      } else if (intent.resend && prior!=null && prior.jobId.isNotEmpty) {
        final exact=(await singingRequests.playableMenu()).where((j)=>
            j.id==prior.jobId && j.attempt==prior.attempt).firstOrNull;
        if(exact==null)return (state:'song_notice',fact:'上次的那份录音不可用了，请重新选歌。');
        request=_QqSongMenu.recording(exact);
        jobId=exact.id;
        attempt=exact.attempt;
      }
    }
    if (intent.clarification.isNotEmpty) return (state:'',fact:intent.clarification);
    if (request==null) return (state:'',fact:'请说明要听哪首歌或哪个版本。');
    if (!o.voiceEnabled) return (state: '', fact: '当前 QQ 语音发送开关关闭，暂时没法在群里发歌。');
    if (!await current()) throw const BrainWorkInvalidated();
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
      selectedJob:jobId,selectedAttempt:attempt,
      sourceSeq:row['seq'] as int,sourceVersion:row['version'] as int,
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
    // A full command can select a recording without naming its job ID.
    // Remember the actual take so a follow-up source title is not a replay.
    if (ticket.jobId.isNotEmpty && const {'ready','sent','sending','uncertain'}.contains(ticket.state)) {
      menu?.attempted[requester]=ticket.jobId;
    }
    if (ticket.state == 'ready') {
      final result = await _deliverGroupSong(ticket, c, o, b.fence);
      if (result == 'sent') return (state: 'sent', fact: '');
      if (result == 'claimed') {
        return (state: 'song_delivery_pending', fact: '');
      }
      return (
        state: 'song_notice',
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
        'received_at','seq','sender','conversation_id','role','content','mentioned',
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
            QqSingingIntent.replyWindowMs && await QqSingingRequests.stillRequested(sql,row);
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

    if (await resting() || !await allowedNow()) return 'unavailable';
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
          if (await resting() || !await valid()) throw QqApiException('stopped');
          sending = true;
        },
      );
      if (receipt.id.trim().isEmpty) {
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
  _QqSongMenu(this.shown,this.labels,this.next,this.hasMore,this.through,this.expires);
  final List<SingingJob> shown;
  final List<String> labels;
  final int next, through, expires;
  final bool hasMore;
  final attempted=<String,String>{};
  String get text => shown.isEmpty ? '我这儿还没有录好的歌。'
      : [...labels, if(hasMore)'还有一页，可以说“下一页”。','想听哪首？'].join('\n');

  QqSingingIntent? answer(Map<String,Object?> row) {
    if(row['role']!='user' || (row['seq'] as int)<=through)return null;
    final outer=row['content'] as String? ?? '';
    if(QqMentionTargets.inText(outer).isNotEmpty && row['mentioned']!=1)return null;
    final text=QqMentionTargets.withoutLeadingMentions(outer).trim();
    if(hasMore && text=='下一页')return const QqSingingIntent(null,menu:true,menuAnswer:true);
    final key=SongTitleMatch.normalize(text);
    if(key.isEmpty || RegExp(r'^[+-]\s*\d+$').hasMatch(text))return null;
    final ordinal=SongTitleMatch.menuIndex(text, shown.length);
    var matches=<SingingJob>[];
    var shorthand=false;
    if(ordinal!=null){
      if(ordinal<0 || ordinal>=shown.length)return null;
      matches=[shown[ordinal]];
    }else{
      matches=[
        for (var i=0; i<labels.length; i++)
          if (SongTitleMatch.menuLabel(text,labels[i])) shown[i],
      ];
      if (matches.isEmpty) {
        if (text.contains('？') || text.contains('?')) return null;
        matches=shown.where((s)=>SongTitleMatch.catalog(text,s.catalogTitles,
            artist:s.artist,original:s.requestedArtist) ||
            s.versionTitle.replaceAll(' ','')==text.replaceAll(' ','')).toList();
      }
      if(matches.isEmpty && key.runes.length>=2){
        shorthand=true;
        matches=shown.where((s)=>SongTitleMatch.normalize(s.displayTitle).contains(key)).toList();
      }
    }
    if(matches.isEmpty)return null;
    if(matches.length!=1)return const QqSingingIntent(null,menuAnswer:true,
        clarification:'有多个版本，请按这页歌单的序号指定。');
    final song=matches.single;
    if(ordinal==null && attempted[row['sender']]==song.id) {
      return const QqSingingIntent(null,menuAnswer:true,status:true);
    }
    return QqSingingIntent(recording(song),menuAnswer:true,alias:shorthand,
        jobId:song.id,attempt:song.attempt);
  }

  static SingingRequest recording(SingingJob song) =>
      SingingRequest(song.displayTitle,aCappella:song.aCappella,
        artist:song.artist,replayOnly:true,pitchMode:song.pitchMode,pitchSpecified:true,
        styleSpecified:true,segmentMode:song.segmentMode,segmentSpecified:true,
        segmentStartMs:song.segmentStartMs,segmentEndMs:song.segmentEndMs);
}
