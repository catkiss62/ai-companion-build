part of 'singing_service.dart';

extension SingingConfirmation on SingingService {
  /// The caller resolves a contextual re-send against the previous card. This
  /// path can only link a locally playable, completed recording.
  Future<SingingJob?> replayRecording(
    String jobId, {
    required String requestId,
  }) async {
    await initialize();
    final epoch = _epoch;
    return _serial(() async {
      if (epoch != _epoch || _closed) return null;
      final target = byId(jobId), existing = forRequest(requestId);
      if (target == null || !await _validRecording(target)) return null;
      if (existing != null) return existing.id == target.id ? existing : null;
      return _linkRecording(
        target,
        requestId,
        guard: (txn) async {
          final previous = await SingingChatRecords.previousTurn(
            txn,
            requestId,
          );
          return previous != null &&
              previous.jobId == target.id &&
              previous.attempt == target.attempt &&
              previous.scope == target.scope &&
              previous.status == 'completed';
        },
      );
    });
  }

  /// Only a reply immediately following the recorded assistant question is
  /// offered by the chat controller. Check the same relation in the commit.
  Future<SingingJob?> respondToConfirmation(
    String text, {
    required String requestId,
    required String jobId,
    required String questionMessageId,
  }) => _answerConfirmation(
    text,
    requestId: requestId,
    jobId: jobId,
    questionMessageId: questionMessageId,
  );

  Future<void> confirmCard(SingingJob card, {int choice = 1}) async {
    final result = await _answerConfirmation(
      card.localChoices.isEmpty ? '确认' : '第${choice}个',
      requestId: card.requestId,
      jobId: card.id,
      card: card,
    );
    if (result == null) throw StateError('这张点歌卡已更新，请查看当前记录。');
  }

  Future<SingingJob?> _answerConfirmation(
    String text, {
    required String requestId,
    required String jobId,
    String? questionMessageId,
    SingingJob? card,
  }) async {
    await initialize();
    final epoch = _epoch;
    return _serial(() async {
      if (_closed || epoch != _epoch) return null;
      final pending = byId(jobId);
      final existing = forRequest(requestId);
      if (card == null && existing != null) {
        return existing.id == jobId || _links[jobId] == existing.id
            ? existing
            : null;
      }
      if (pending == null ||
          pending.status != 'awaiting_confirmation' ||
          pending.scope != _scope ||
          card != null &&
              (card.scope != pending.scope ||
                  card.attempt != pending.attempt)) {
        return null;
      }
      final answer = text.trim().toLowerCase().replaceAll(
        RegExp(r'[\s，,。.!！~～]+'),
        '',
      );
      if (answer.isEmpty || answer.length > 120) return null;
      final no = RegExp(
        r'^(?:不是这(?:首|个)|不是|不对|不(?:是)?这首|不要(?:了|这首)?|不用(?:了)?|别唱了|取消(?:吧)?|算了|否)$',
      ).hasMatch(answer);
      final yes = RegExp(
        r'^(?:对(?:的|就是这首|就是它)?|是(?:的|这首)?|嗯+(?:对)?|就是(?:它|这首|这个)|没错|确认|同意|可以(?:下载)?|继续(?:下载)?|好(?:的|啊|吧)?|yes|ok)$',
      ).hasMatch(answer);
      final options = pending.localChoices.map(byId).toList();
      SingingJob? selection;
      if (!no && options.isNotEmpty) {
        if (options.length == 1 && yes) {
          selection = options.first;
        } else {
          final index = SongTitleMatch.menuIndex(answer, options.length);
          if (index != null) {
            if (index < 0 || index >= options.length) return null;
            selection = options[index];
          } else {
            final rows = SingingChatRecords.numberedChoices(pending).split('\n');
            if (rows.length == options.length) {
              final named = [
                for (var i = 0; i < rows.length; i++)
                  if (SongTitleMatch.menuLabel(text, rows[i])) options[i],
              ];
              if (named.length == 1) selection = named.single;
            }
          }
          if (selection == null) {
            final named = options
                .whereType<SingingJob>()
                .where(
                  (song) =>
                      answer == song.artist.toLowerCase() ||
                      SongTitleMatch.catalog(
                        text,
                        song.catalogTitles,
                        artist: song.artist,
                        original: song.requestedArtist,
                      ),
                )
                .toList();
            if (named.length == 1) selection = named.single;
          }
        }
        if (selection == null) return null;
      } else if (!no &&
          !yes &&
          (pending.allowMuxed ||
              pending.selectedTitle.isEmpty ||
              !SongTitleMatch.exact(answer, pending.selectedTitle))) {
        return null;
      }
      Future<bool> questionCurrent(DatabaseExecutor txn) async {
        if (card != null) return SingingChatRecords.stillSame(txn, pending);
        final question = await SingingChatRecords.previousTurn(txn, requestId);
        return question != null &&
            question.jobId == jobId &&
            question.messageId == questionMessageId &&
            question.attempt == pending.attempt &&
            question.scope == pending.scope &&
            question.status == 'awaiting_confirmation' &&
            await SingingChatRecords.stillSame(txn, pending);
      }

      // A remote spelling confirmation can identify a recording we already
      // finished. Keep the original source/version, without another render.
      if (!no &&
          selection == null &&
          !pending.forceNew &&
          pending.selectedLink.isNotEmpty &&
          _pack != null) {
        for (final song in jobs) {
          if (song.modelIdentity == _pack!.identity &&
              song.aCappella == pending.aCappella &&
              song.pitchMode == pending.pitchMode &&
              song.matchesSegment(
                pending.segmentMode,
                pending.segmentStartMs,
                pending.segmentEndMs,
              ) &&
              !song.isPreview &&
              [
                song.pageUrl,
                song.sourceLink,
                song.selectedLink,
              ].contains(pending.selectedLink) &&
              await _validRecording(song)) {
            selection = song;
            break;
          }
        }
      }
      if (selection != null) {
        if (!await _validRecording(selection)) return null;
        return _linkRecording(
          selection,
          requestId,
          waiting: pending,
          recordingTitle: SingingJob.isGroupApproval(requestId) ? '' : pending.recordingTitle,
          guard: questionCurrent,
        );
      }
      final next = no
          ? pending.update(status: 'cancelled', stage: '已取消', error: '')
          : pending.update(
              status: 'queued',
              stage: '等待开始',
              error: '',
              attempt: const Uuid().v4(),
              progress: 0,
            );
      return _queue(
        next,
        aliases: {
          if (card == null) SingingJob.idForRequest(requestId): pending.id,
        },
        guard: questionCurrent,
      );
    });
  }
}

extension _SingingCatalog on SingingService {
  Future<bool> _validRecording(SingingJob job) async {
    if (!job.playable) return false;
    try {
      return await SingingService.recordingDuration(
            File(job.outputPath),
            job,
          ) !=
          null;
    } on FileSystemException {
      return false;
    }
  }

  Future<SingingJob?> _checkCatalog(
    SingingRequest request,
    SingingJob incoming,
    Future<bool> Function(DatabaseExecutor)? approvalGuard,
  ) async {
    final exact = <SingingJob>[], near = <SingingJob>[];
    final segmentRequested =
        !request.replayOnly ||
        request.segmentSpecified ||
        request.segmentMode != 'full';
    final pitchRequested =
        !request.replayOnly ||
        request.pitchSpecified ||
        request.pitchMode != 'original';
    for (final song in jobs) {
      if (!song.playable) continue;
      if (!request.replayOnly &&
          (_pack == null || song.modelIdentity != _pack!.identity)) {
        continue;
      }
      if ((!request.replayOnly ||
              request.styleSpecified ||
              request.aCappella) &&
          song.aCappella != request.aCappella) {
        continue;
      }
      if (segmentRequested &&
          (song.isPreview ||
              !song.matchesSegment(
                request.segmentMode,
                request.segmentStartMs,
                request.segmentEndMs,
              ))) {
        continue;
      }
      if (pitchRequested && song.pitchMode != request.pitchMode &&
          !(song.pitchMode.startsWith('shift:') && !request.pitchSpecified && request.pitchMode == 'original')) continue;
      if (!SongTitleMatch.artistMatches(
        incoming.requestedArtist,
        song.artist,
        song.requestedArtist,
      )) {
        continue;
      }
      final List<SingingJob> target;
      if (incoming.sourceLink.isNotEmpty) {
        if (!SongSource.agreesWithRecording(
              incoming.sourceLink,
              song.pageUrl,
            ) ||
            !SongSource.agreesWithRecording(
              incoming.selectedLink,
              song.pageUrl,
            ))
          continue;
        if (![song.sourceLink, song.selectedLink, song.pageUrl].any(
          (link) =>
              link == incoming.sourceLink ||
              link.isNotEmpty && link == incoming.selectedLink,
        )) {
          continue;
        }
        target = exact;
      } else {
        final names = song.catalogTitles;
        if (SongTitleMatch.catalog(
          incoming.title,
          names,
          artist: song.artist,
          original: song.requestedArtist,
          requestedArtist: incoming.requestedArtist,
        )) {
          target = exact;
        } else if (request.replayOnly &&
            names.any((name) => SongTitleMatch.near(incoming.title, name))) {
          target = near;
        } else {
          continue;
        }
      }
      if (!await _validRecording(song)) continue;
      // Re-recording the same identifiable version yields one suggestion, newest first.
      if (song.modelIdentity.isNotEmpty &&
          song.pageUrl.isNotEmpty &&
          target.any(
            (other) =>
                other.pageUrl == song.pageUrl &&
                other.modelIdentity == song.modelIdentity &&
                other.aCappella == song.aCappella &&
                other.isPreview == song.isPreview &&
                other.pitchMode == song.pitchMode &&
                other.segmentMode == song.segmentMode &&
                other.segmentStartMs == song.segmentStartMs &&
                other.segmentEndMs == song.segmentEndMs,
          )) {
        continue;
      }
      target.add(song);
    }
    if (!request.replayOnly && !request.pitchSpecified && exact.any((song) => song.pitchMode == 'original')) {
      exact.removeWhere((song) => song.pitchMode.startsWith('shift:'));
    }
    if (exact.length == 1) {
      return _linkRecording(
        exact.single,
        incoming.requestId,
        recordingTitle: SingingJob.isGroupApproval(incoming.requestId) ? '' : incoming.recordingTitle,
        guard: approvalGuard,
      );
    }
    final options = (exact.isNotEmpty ? exact : near).take(4).toList();
    if (options.isNotEmpty) {
      final labels = options.map((song) {
        final title = song.displayTitle;
        return [
          '《$title》',
          if (song.artist.isNotEmpty) song.artist,
          song.aCappella ? '清唱' : '带伴奏',
          song.segmentLabel,
          song.pitchLabel,
          if (song.modelName.isNotEmpty) '声线预设：${song.modelName}',
        ].join(' · ');
      }).toList();
      final question = options.length == 1
          ? '你说的是${labels.single}吗？'
          : '找到了几个录音，按录制时间从新到旧排列，想听哪一个？${[for (var i = 0; i < labels.length; i++) '${i + 1}. ${labels[i]}'].join('；')}';
      return _queue(
        incoming.update(
          status: 'awaiting_confirmation',
          stage: '等你确认',
          localChoices: options.map((e) => e.id).toList(),
          error: question,
        ),
        requireUserTurn: true,
        guard: approvalGuard,
      );
    }
    if (request.replayOnly) {
      return _queue(
        incoming.update(
          status: 'unavailable',
          stage: '没有可播放的成品',
          error: '本机没有找到这首歌的对应录音。请补充歌名、歌手或唱法。',
        ),
        requireUserTurn: true,
        guard: approvalGuard,
      );
    }
    // Repeated App turns share a render, not a new ticket or a fresh take.
    // The original job alone owns its worker, consent and eventual delivery.
    if (!request.forceNew && !SingingJob.isGroupApproval(incoming.requestId) &&
        !incoming.isPitchEdit && !_modelBusy && modelIdentity.isNotEmpty) {
      for (final song in jobs) {
        if (_samePendingSong(song, incoming)) {
          return _linkRecording(
            song,
            incoming.requestId,
            pendingRequest: incoming,
            guard: approvalGuard,
          );
        }
      }
    }
    return null;
  }

  bool _samePendingSong(SingingJob song, SingingJob incoming) {
    if (!song.active || song.scope != incoming.scope ||
        song.modelIdentity != modelIdentity ||
        !song.notifyChat || song.forceNew || song.isPitchEdit || song.replayOnly ||
        SingingJob.isGroupApproval(song.requestId) ||
        song.aCappella != incoming.aCappella ||
        song.pitchMode != incoming.pitchMode ||
        !song.matchesSegment(
          incoming.segmentMode, incoming.segmentStartMs, incoming.segmentEndMs,
        ) ||
        song.sourceLink != incoming.sourceLink ||
        SongTitleMatch.normalize(song.requestedArtist) !=
            SongTitleMatch.normalize(incoming.requestedArtist)) {
      return false;
    }
    if (song.sourceLink.isNotEmpty) {
      // Different hand-written labels must not silently rename the first job.
      return song.recordingTitle == incoming.recordingTitle;
    }
    // An explicitly confirmed replacement may no longer be the requested title.
    return SongTitleMatch.exact(incoming.title,
        song.selectedTitle.isEmpty ? song.title : song.selectedTitle);
  }

  Future<SingingJob> _linkRecording(
    SingingJob target,
    String requestId, {
    SingingJob? waiting,
    SingingJob? pendingRequest,
    String recordingTitle = '',
    Future<bool> Function(DatabaseExecutor)? guard,
  }) async {
    final scope = _scope, epoch = _epoch;
    final fence = await _captureOwner();
    if (fence == null) throw StateError(SingingService._devicePaused);
    if (recordingTitle.isNotEmpty) {
      target = target.update(recordingTitle: recordingTitle);
    }
    final links = {
      SingingJob.idForRequest(requestId): target.id,
      if (waiting != null) waiting.id: target.id,
    };
    final ok = await _db.setSettingsAtomically(
      {
        if (recordingTitle.isNotEmpty)
          '${SingingService._prefix}${target.id}': jsonEncode(target.toMap()),
        for (final e in links.entries)
          '${SingingService._linkPrefix}${e.key}': e.value,
      },
      guardKey: AppDatabase.videoRestoreScopeKey,
      expectedGuardValue: scope,
      workFence: fence,
      sourceGuard: (txn) async {
        if (guard != null && !await guard(txn)) return false;
        if (guard == null || !SingingJob.isGroupApproval(requestId)) {
          final source = await txn.rawQuery(
            "SELECT 1 FROM messages WHERE id=? AND role='user' LIMIT 1",
            [requestId],
          );
          if (source.isEmpty) return false;
        }
        final raw = await BrainWorkFence.value(
          txn,
          '${SingingService._prefix}${target.id}',
        );
        final current = SingingService._decode(raw, '');
        if (current == null || current.attempt != target.attempt ||
            current.id != target.id || current.scope != target.scope) {
          return false;
        }
        if (pendingRequest != null) {
          return waiting == null && recordingTitle.isEmpty &&
              _samePendingSong(current, pendingRequest);
        }
        if (current.status != 'completed') return false;
        if (waiting != null) {
          await txn.update(
            'settings',
            {'value': target.id},
            where: 'key GLOB ? AND value=?',
            whereArgs: ['${SingingService._linkPrefix}*', waiting.id],
          );
          await txn.delete(
            'settings',
            where: 'key=?',
            whereArgs: ['${SingingService._prefix}${waiting.id}'],
          );
        }
        return true;
      },
    );
    if (!ok || _closed || epoch != _epoch || scope != _scope) {
      throw StateError('录音或原会话已经改变');
    }
    if (recordingTitle.isNotEmpty) _jobs[target.id] = target;
    _adoptRecordingLinks(links, waiting, target);
    return target;
  }
}
