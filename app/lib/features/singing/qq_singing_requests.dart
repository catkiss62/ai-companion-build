import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../../core/database/app_database.dart';
import '../../core/database/brain_work_fence.dart';
import '../../core/database/conversation_source_store.dart';
import '../../core/database/qq_singing_cleanup.dart';
import '../../core/models/chat_message.dart';
import '../../integrations/qq_private/qq_private_config.dart';
import '../../integrations/qq_private/qq_singing_intent.dart';
import 'qq_singing_ticket.dart';
import 'singing_request.dart';
import 'singing_service.dart';
import 'singing_model_store.dart';
import 'song_title_match.dart';
import 'song_source.dart';
import 'qq_singing_notice.dart';

export 'qq_singing_ticket.dart';

part 'qq_singing_ticket_index.dart';

/// The QQ worker only reads complete local recordings. It never owns the
/// native renderer. Queuing a new recording requires the App approval below.
class QqSingingRequests {
  QqSingingRequests(
    this.db, {
    Future<Directory> Function()? supportDirectory,
    Future<String> Function()? currentScope,
    this.publishNotices = false,
    SongSource? source,
  }) : _source = source ?? SongSource(),
       _support = supportDirectory ?? getApplicationSupportDirectory,
       _currentScope = currentScope ?? configuredScope;
  final AppDatabase db;
  final SongSource _source;
  final Future<Directory> Function() _support;
  final Future<String> Function() _currentScope;
  final bool publishNotices;
  static const _prefix = AppDatabase.qqSingingLocalPrefix;
  static String _ticketKey(String scope, String id) =>
      '${_prefix}row:$scope:$id';
  static Future<String> configuredScope() async {
    final c = await QqPrivateConfig.read();
    return c.appId.isEmpty || c.namespace.isEmpty
        ? ''
        : qqSongDigest([c.appId, c.namespace, c.owner]);
  }

  String _anchorKey(String scope, String group, String message, String epoch) =>
      '${_prefix}anchor:${qqSongDigest([scope, group, message, epoch])}';
  Future<bool> _authority(
    DatabaseExecutor sql,
    QqSingingTicket t,
    String device,
  ) async =>
      t.device == device &&
      await BrainWorkFence.value(sql, AppDatabase.videoRestoreScopeKey) ==
          t.restore &&
      await BrainWorkFence.value(sql, 'qq_master_enabled_v2') == '1' &&
      await BrainWorkFence(identity: t.authority).matches(sql);
  Future<SingingJob?> _job(DatabaseExecutor sql, String id, String path) async {
    final v = await BrainWorkFence.value(sql, 'singing_record_v1:$id');
    if (v.isEmpty) return null;
    return _decodeSong(v, path);
  }

  SingingJob? _decodeSong(String raw, String root) {
    try {
      return SingingJob.fromMap(jsonDecode(raw) as Map<String, dynamic>, root);
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  Future<bool> _valid(SingingJob job) async {
    try {
      return job.playable &&
          await SingingService.recordingDuration(File(job.outputPath), job) !=
              null;
    } on FileSystemException {
      return false;
    }
  }

  Future<List<SingingJob>> playableMenu() async {
    final root = '${(await _support()).path}/singing/songs';
    final rows = await (await db.database).query('settings', columns: ['value'],
        where: 'key >= ? AND key < ?', whereArgs: ['singing_record_v1:', 'singing_record_v1;']);
    final recordings = <SingingJob>[];
    for (final row in rows) {
      final job = _decodeSong(row['value'] as String, root);
      if (job != null && await _valid(job)) recordings.add(job);
    }
    recordings.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return recordings;
  }

  Future<List<SingingJob>> _catalog(SingingRequest request, String root) async {
    if (request.forceNew) return const [];
    final rows = await (await db.database).query(
      'settings',
      columns: ['value'],
      where: 'key >= ? AND key < ?',
      whereArgs: ['singing_record_v1:', 'singing_record_v1;'],
    );
    final matches = <SingingJob>[];
    String? canonical;
    for (final r in rows) {
      final song = _decodeSong(r['value'] as String, root);
      if (song == null || !song.playable) continue;
      if (request.sourceLink.isNotEmpty) {
        if (!SongSource.agreesWithRecording(request.sourceLink, song.pageUrl))
          continue;
        final urls = [song.pageUrl, song.sourceLink, song.selectedLink];
        if (!urls.contains(request.sourceLink)) {
          canonical ??= await _source.catalogLink(request.sourceLink);
          if (!urls.contains(canonical) ||
              !SongSource.agreesWithRecording(canonical, song.pageUrl))
            continue;
        }
      } else {
        final titles = song.catalogTitles;
        final direct = titles.any((x) => SongTitleMatch.exact(request.title, x));
        // Split an unquoted artist only against actual credited catalog pairs.
        final credited = request.artist.isEmpty && [song.artist,song.requestedArtist]
            .where((a)=>a.isNotEmpty).any((a)=>titles.any((x)=>SongTitleMatch.exact(request.title,'${a}的$x')));
        if (!direct && !credited) continue;
      }
      if (!SongTitleMatch.artistMatches(
        request.artist,
        song.artist,
        song.requestedArtist,
      )) {
        continue;
      }
      if ((!request.replayOnly ||
              request.styleSpecified ||
              request.aCappella) &&
          song.aCappella != request.aCappella) {
        continue;
      }
      if ((!request.replayOnly ||
              request.pitchSpecified ||
              request.pitchMode != 'original') &&
          song.pitchMode != request.pitchMode &&
          !(song.pitchMode.startsWith('shift:') && !request.pitchSpecified && request.pitchMode == 'original')) {
        continue;
      }
      if ((!request.replayOnly ||
              request.segmentSpecified ||
              request.segmentMode != 'full') &&
          (song.isPreview ||
              !song.matchesSegment(
                request.segmentMode,
                request.segmentStartMs,
                request.segmentEndMs,
              ))) {
        continue;
      }
      if (await _valid(song)) matches.add(song);
    }
    if (!request.replayOnly && !request.pitchSpecified &&
        matches.any((song) => song.pitchMode == 'original')) {
      matches.removeWhere((song) => song.pitchMode.startsWith('shift:'));
    }
    String currentModel = '';
    if (matches.length > 1 &&
        matches.any((j) => j.modelIdentity != matches.first.modelIdentity)) {
      final songFolder = Directory(root);
      final modelStore = SingingModelStore(
        Directory('${songFolder.parent.path}/models'),
      );
      currentModel = (await modelStore.describeInstalled())?.identity ?? '';
    }
    matches.sort((a, b) {
      if (currentModel.isNotEmpty &&
          (a.modelIdentity == currentModel) !=
              (b.modelIdentity == currentModel)) {
        return a.modelIdentity == currentModel ? -1 : 1;
      }
      return b.createdAt.compareTo(a.createdAt);
    });
    final seen = <String>{};
    return matches
        .where(
          (j) => seen.add(
            j.pageUrl.isEmpty
                ? j.id
                : jsonEncode([
                    j.pageUrl,
                    j.aCappella,
                    j.isPreview,
                    j.segmentMode,
                    j.segmentStartMs,
                    j.segmentEndMs,
                    j.pitchMode,
                  ]),
          ),
        )
        .toList();
  }

  Future<QqSingingTicket> submit({
    required String scope,
    required String group,
    required String requester,
    required String requesterName,
    required String groupName,
    required String messageId,
    required SingingRequest request,
    required int receivedAt,
    String conversationId = '',
    String selectedJob = '',
    String selectedAttempt = '',
    int? sourceSeq,
    int? sourceVersion,
    BrainWorkFence? fence,
    Future<bool> Function(DatabaseExecutor)? guard,
  }) async {
    if ([scope, group, requester, messageId].any((v) => v.isEmpty) ||
        scope != await _currentScope()) {
      throw const BrainWorkInvalidated();
    }
    final sql = await db.database, device = await db.ensureDeviceId();
    final path = '${(await _support()).path}/singing/songs';
    final hits = selectedJob.isEmpty ? await _catalog(request, path) : <SingingJob>[];
    if (selectedJob.isNotEmpty) {
      final selected=await _job(sql,selectedJob,path);
      if (selected!=null && selected.attempt==selectedAttempt && request.replayOnly &&
          selected.displayTitle==request.title && selected.pitchMode==request.pitchMode &&
          selected.aCappella==request.aCappella && selected.playable && await _valid(selected)) {
        hits.add(selected);
      }
    }
    final signature = selectedJob.isEmpty ? QqSingingTicket.signatureFor(request)
        : qqSongDigest([QqSingingTicket.signatureFor(request),selectedJob,selectedAttempt]);
    final owner =
        fence ??
        await db.captureBrainWorkFence(
          settingKeys: ['conversation_context_reset_at'],
        );
    if (owner == null) throw const BrainWorkInvalidated();
    final t = await sql.transaction((txn) async {
      if (!await owner.matches(txn) ||
          await BrainWorkFence.value(txn, 'qq_master_enabled_v2') != '1' ||
          (guard != null && !await guard(txn))) {
        throw const BrainWorkInvalidated();
      }
      final restore = await BrainWorkFence.value(
        txn,
        AppDatabase.videoRestoreScopeKey,
      );
      final anchor = _anchorKey(scope, group, messageId, restore);
      final existingId = await BrainWorkFence.value(txn, anchor);
      if (existingId.isNotEmpty) {
        final known = await _get(txn, scope, existingId);
        if (known == null || !await _authority(txn, known, device)) {
          throw const BrainWorkInvalidated();
        }
        return known.messageId == messageId
            ? known
            : known.withFields({'state': 'superseded'});
      }
      await _prune(txn, scope, receivedAt);
      final openKey = _openKey(scope, group, requester, signature);
      final previousId = await BrainWorkFence.value(txn, openKey);
      var previous = previousId.isEmpty
          ? null
          : await _get(txn, scope, previousId);
      if (previous != null && !await _authority(txn, previous, device)) {
        previous = null;
      }
      if (previous != null &&
          previous.state == 'sending' &&
          DateTime.now().millisecondsSinceEpoch - previous.claimedAt <
              const Duration(minutes: 5).inMilliseconds) {
        await _rememberAnchor(txn, scope, receivedAt, anchor, previous.id);
        return previous.withFields({'state': 'superseded'});
      }
      if (previous != null && receivedAt < previous.receivedAt) {
        await _rememberAnchor(txn, scope, receivedAt, anchor, previous.id);
        return previous.withFields({'state': 'superseded'});
      }

      final actual = <SingingJob>[];
      for (final h in hits) {
        final j = await _job(txn, h.id, path);
        if (j?.playable == true && j!.attempt == h.attempt) actual.add(j);
      }
      final job = actual.length == 1 ? actual.single : null;
      if (previous != null &&
          previous.jobId.isNotEmpty &&
          !actual.any(
            (j) => j.id == previous!.jobId && j.attempt == previous.attempt,
          )) {
        final last = await _job(txn, previous.jobId, path);
        if (last == null ||
            last.attempt != previous.attempt ||
            !await _valid(last)) {
          await _put(txn, previous.withFields({'state': 'unavailable'}));
          previous = null;
        } else if (request.pitchSpecified && last.pitchMode!=request.pitchMode ||
            previous.request.pitchSpecified!=request.pitchSpecified || selectedJob.isNotEmpty) {
          previous = null;
        }
      }
      final id = previous?.id ?? const Uuid().v4();
      final approved = previous?.state == 'approved';
      final keep = previous != null && previous.jobId.isNotEmpty;
      final t = QqSingingTicket({
        if (previous != null) ...previous.data,
        'scope': scope,
        'group': group,
        'requester': requester,
        'requesterName': requesterName == requester ? '' : requesterName,
        'groupName': groupName == group ? '' : groupName,
        'id': id,
        'messageId': messageId,
        'conversationId': conversationId,
        if (sourceSeq!=null) 'sourceSeq':sourceSeq,
        if (sourceVersion!=null) 'sourceVersion':sourceVersion,
        'request': QqSingingTicket.encodeRequest(request),
        'receivedAt': receivedAt,
        'signature': signature,
        'restore': restore,
        'device': device,
        'authority': owner.identity,
        'state': approved
            ? 'approved'
            : keep || job != null
            ? 'ready'
            : actual.length > 1
            ? 'ambiguous'
            : request.replayOnly
            ? 'unavailable'
            : 'pending',
        'jobId': keep ? previous.jobId : job?.id ?? '',
        'attempt': keep ? previous.attempt : job?.attempt ?? '',
        'notified': previous?.notified ?? false,
      });
      await _put(txn, t);
      await _rememberAnchor(txn, scope, receivedAt, anchor, id);
      return t;
    });
    if (publishNotices && t.state == 'pending' && !t.notified) {
      wakeQqSingingNotice(this);
    }
    return _productionState(sql, t, path);
  }

  Future<QqSingingTicket> _productionState(
    DatabaseExecutor sql,
    QqSingingTicket t,
    String root,
  ) async {
    if (t.state != 'approved') return t;
    final id = SingingJob.idForRequest(t.renderRequest);
    final alias = await BrainWorkFence.value(sql, 'singing_link_v1:$id');
    final job = await _job(sql, alias.isEmpty ? id : alias, root);
    return _showJobState(t, job);
  }

  QqSingingTicket _showJobState(QqSingingTicket ticket, SingingJob? job) =>
      switch (job?.status) {
        'cancelled' => ticket.withFields({'state': 'production_cancelled'}),
        'failed' ||
        'unavailable' => ticket.withFields({'state': 'production_failed'}),
        'interrupted' => ticket.withFields({'state': 'production_interrupted'}),
        _ => ticket,
      };

  Future<List<QqSingingTicket>> appTickets() async {
    final scope = await _currentScope();
    return scope.isEmpty ? [] : _currentRows(scope);
  }

  Future<List<QqSingingTicket>> _currentRows(
    String scope, {
    String? index,
    String? start,
  }) async {
    final sql = await db.database;
    final source = await _rows(sql, scope, index: index, start: start);
    if (source.isEmpty) return [];
    final device = await db.ensureDeviceId();
    final root = '${(await _support()).path}/singing/songs';
    return sql.transaction((txn) async {
      final result = <QqSingingTicket>[];
      for (final snapshot in source) {
        var r = await _get(txn, scope, snapshot.id);
        if (r == null) continue;
        if (!await _authority(txn, r, device)) {
          // Temporary standby or a stopped QQ worker can resume; a reverted
          // save or a changed durable identity cannot resume this request.
          var obsolete =
              r.device != device ||
              await BrainWorkFence.value(
                    txn,
                    AppDatabase.videoRestoreScopeKey,
                  ) !=
                  r.restore;
          for (final k in r.authority.entries) {
            if (await BrainWorkFence.value(txn, k.key) != k.value) {
              obsolete = true;
              break;
            }
          }
          if (obsolete) {
            await forgetQqSongTicket(txn, _ticketKey(scope, r.id), r.id);
          }
          continue;
        }
        if ({'pending','approved','ready'}.contains(r.state) && !await _sourceCurrent(txn,r)) {
          r = r.withFields({'state':'withdrawn'});
          await _put(txn,r);
        }
        if (r.state == 'sending' &&
            DateTime.now().millisecondsSinceEpoch - r.claimedAt >
                const Duration(minutes: 5).inMilliseconds) {
          r = r.withFields({'state': 'uncertain', 'token': ''});
          await _put(txn, r);
        }
        if (r.state == 'approved') {
          final id = SingingJob.idForRequest(r.renderRequest);
          final alias = await BrainWorkFence.value(txn, 'singing_link_v1:$id');
          final j = await _job(txn, alias.isEmpty ? id : alias, root);
          if (j?.playable == true) {
            r = r.withFields({
              'state': 'ready',
              'jobId': j!.id,
              'attempt': j.attempt,
            });
            await _put(txn, r);
          } else if (j != null) {
            r = _showJobState(r, j);
          } else if (r.dispatched) {
            r = r.withFields({'state': 'unavailable'});
            await _put(txn, r);
          }
        }
        result.add(r);
      }
      return result..sort((a, b) => b.receivedAt.compareTo(a.receivedAt));
    });
  }

  Future<List<QqSingingTicket>> pendingNotices() async {
    final scope = await _currentScope();
    return scope.isEmpty
        ? []
        : _currentRows(scope, index: _noticePrefix(scope));
  }

  Future<List<QqSingingTicket>> readyForScope(
    String scope, {
    int minReceivedAt = 0,
  }) async {
    if (scope.isEmpty) return [];
    final sql = await db.database, prefix = _duePrefix(scope);
    final start = prefix + _stamp(minReceivedAt);
    // The five-second QQ tick touches only two indexed EXISTS probes when idle.
    final due = await _any(sql, prefix, start: start);
    final notices = publishNotices && await _any(sql, _noticePrefix(scope));
    if (!due && !notices || scope != await _currentScope()) return [];
    if (notices) wakeQqSingingNotice(this);
    if (!due) return [];
    return (await _currentRows(scope, index: prefix, start: start))
        .where((t) => t.state == 'ready' && t.receivedAt >= minReceivedAt)
        .toList();
  }

  Future<List<QqSingingTicket>> openForRequester(
    String scope,
    String group,
    String requester,
  ) async {
    if (await _currentScope() != scope) return [];
    final rows = await _currentRows(
      scope,
      index: _personPrefix(scope, group, requester),
    );
    return rows
        .where(
          (r) => !{
            'sent',
            'declined',
            'withdrawn',
            'unavailable',
            'ambiguous',
          }.contains(r.state),
        )
        .toList();
  }

  // Page by archive sequence. Hitting a page boundary is not a cancellation.
  static Stream<List<Map<String,Object?>>> _memberPages(
    DatabaseExecutor sql, Map<String,Object?> row,{bool before=false}
  ) async* {
    var cursor=row['seq'];
    while(true){
      final page=await sql.query('qq_archive',columns:['seq','platform_id','role','content','mentioned'],
        where:"conversation_id=? AND sender=? AND seq${before?'<':'>'}? AND role='user' AND accepted_identity=? AND accepted_policy=?",
        whereArgs:[row['conversation_id'],row['sender'],cursor,row['accepted_identity'],row['accepted_policy']],
        orderBy:before?'seq DESC':'seq',limit:80);
      if(page.isEmpty)return;
      yield page;
      if(page.length<80)return;
      cursor=page.last['seq'];
    }
  }

  // Include messages still waiting in the debounce queue. A new independent
  // order owns its own later corrections, even if it never gets submitted.
  static Future<bool> stillRequested(DatabaseExecutor sql, Map<String,Object?> source) async {
    var sameTopic=true;
    await for(final page in _memberPages(sql,source)){
      for(final row in page){
        final next=QqSingingIntent.fromRow(row);
        if(next==null || next.menu){sameTopic=false;continue;}
        if(next.status)continue;
        if(next.localCancel || next.originalPitch && !sameTopic)return true;
        if(next.changesOrder && (sameTopic || QqSingingIntent.namesSongContext(row)))return false;
        if(next.request!=null){
          final first=QqSingingIntent.fromRow(source)?.request;
          return !(first!=null && next.request!.pitchSpecified &&
              SongTitleMatch.normalize(first.title)==SongTitleMatch.normalize(next.request!.title) &&
              first.sourceLink==next.request!.sourceLink);
        }
      }
    }
    return true;
  }

  static Future<bool> _sourceCurrent(DatabaseExecutor sql,QqSingingTicket t) async {
    final seq=t.data['sourceSeq'];
    if(seq==null)return true; // Legacy tickets still need their runtime anchor.
    final rows=await sql.query('qq_archive',
      where:"seq=? AND version=? AND conversation_id=? AND sender=? AND platform_id=? AND role='user'",
      whereArgs:[seq,t.data['sourceVersion'],t.conversationId,t.requester,t.messageId],limit:1);
    return rows.isNotEmpty && await stillRequested(sql,rows.single);
  }

  // Resolve only this member's preceding anchors. Reading a progress
  // question never polls production, changes a lease or renews a ticket.
  Future<QqSingingTicket?> latestFor(String scope,String group,Map<String,Object?> row) async {
    if(await _currentScope()!=scope)return null;
    final sql=await db.database;
    if(!await _any(sql,_ticketKey(scope,'')))return null;
    final epoch=await BrainWorkFence.value(sql,AppDatabase.videoRestoreScopeKey);
    final implicit=!QqSingingIntent.namesSongContext(row) || QqSingingIntent.fromRow(row)?.originalPitch==true;
    await for(final messages in _memberPages(sql,row,before:true)){
      final keys=[for(final m in messages)_anchorKey(scope,group,m['platform_id'] as String,epoch)];
      final anchors=await sql.query('settings',columns:['key','value'],
        where:'key IN (${List.filled(keys.length,'?').join(',')})',whereArgs:keys);
      final ids={for(final a in anchors)a['key']:a['value'] as String};
      for(var i=0;i<keys.length;i++){
        final id=ids[keys[i]];
        if(id==null){
          final preceding=QqSingingIntent.fromRow(messages[i]);
          // A queued order can be superseded before it gets an anchor. Its
          // correction must not fall through and withdraw an older order.
          if(preceding?.localCancel==true || preceding?.request!=null)return null;
          // “重发一下” can follow a progress question but cannot reach
          // through another conversation to revive an unrelated recording.
          if(implicit && preceding?.status!=true)return null;
          continue;
        }
        final t=await _get(sql,scope,id);
        if(t==null || t.group!=group || t.requester!=row['sender'] ||
            t.conversationId!=row['conversation_id'] || t.messageId!=messages[i]['platform_id'] ||
            !await _authority(sql,t,await db.ensureDeviceId()))return null;
        return t;
      }
    }
    return null;
  }

  Future<bool> withdraw(QqSingingTicket t,int controlSeq) async {
    if(await _currentScope()!=t.scope)return false;
    final device=await db.ensureDeviceId();
    return (await db.database).transaction((txn)async{
      final current=await _get(txn,t.scope,t.id);
      if(current==null || current.messageId!=t.messageId || !await _authority(txn,current,device) ||
          !{'pending','approved','ready'}.contains(current.state))return false;
      final rows=await txn.rawQuery('''SELECT 1 FROM qq_archive a JOIN qq_archive b
        ON b.conversation_id=a.conversation_id AND b.sender=a.sender AND b.role='user'
        AND b.seq>a.seq AND b.accepted_policy=a.accepted_policy AND b.accepted_identity=a.accepted_identity
        WHERE a.conversation_id=? AND a.sender=? AND a.platform_id=? AND a.role='user' AND b.seq=? LIMIT 1''',
        [t.conversationId,t.requester,t.messageId,controlSeq]);
      if(rows.isEmpty)return false;
      await _put(txn,current.withFields({'state':'withdrawn'}));
      return true;
    });
  }

  Future<String?> stateOf(QqSingingTicket t) async {
    if (await _currentScope() != t.scope) return null;
    final sql = await db.database, r = await _get(sql, t.scope, t.id);
    if (r == null || !await _authority(sql, r, await db.ensureDeviceId())) {
      return null;
    }
    return r.messageId == t.messageId ? r.state : 'superseded';
  }

  Future<({String token, SingingJob job})?> claim(
    QqSingingTicket t, {
    Future<bool> Function(DatabaseExecutor)? guard,
  }) async {
    if (await _currentScope() != t.scope) return null;
    final root = '${(await _support()).path}/singing/songs',
        device = await db.ensureDeviceId();
    final sql = await db.database;
    final song = await _job(sql, t.jobId, root);
    if (song == null || song.attempt != t.attempt || !await _valid(song)) {
      await sql.transaction((txn) async {
        final row = await _get(txn, t.scope, t.id);
        if (row != null &&
            row.state == 'ready' &&
            row.jobId == t.jobId &&
            row.attempt == t.attempt &&
            row.messageId == t.messageId &&
            await _authority(txn, row, device)) {
          await _put(txn, row.withFields({'state': 'unavailable'}));
        }
      });
      return null;
    }
    return sql.transaction((txn) async {
      final row = await _get(txn, t.scope, t.id),
          j = await _job(txn, t.jobId, root);
      if (row == null ||
          row.state != 'ready' ||
          row.messageId != t.messageId ||
          row.jobId != song.id ||
          row.attempt != song.attempt ||
          j?.playable != true ||
          j!.attempt != song.attempt ||
          !await _authority(txn, row, device) ||
          !await _sourceCurrent(txn,row) ||
          (guard != null && !await guard(txn))) {
        return null;
      }
      final token = const Uuid().v4();
      await _put(
        txn,
        row.withFields({
          'state': 'sending',
          'token': token,
          'claimedAt': DateTime.now().millisecondsSinceEpoch,
        }),
      );
      return (token: token, job: song);
    });
  }

  Future<bool> isClaimCurrent(QqSingingTicket t, String token) async {
    if (await _currentScope() != t.scope) return false;
    final device = await db.ensureDeviceId(),
        root = '${(await _support()).path}/singing/songs';
    final sql = await db.database;
    final row = await _get(sql, t.scope, t.id);
    if (row == null ||
        row.messageId != t.messageId ||
        row.state != 'sending' ||
        row.token != token ||
        !await _authority(sql, row, device)) {
      return false;
    }
    final j = await _job(sql, row.jobId, root);
    return j != null && j.attempt == row.attempt && row.jobId==t.jobId && row.attempt==t.attempt &&
        await _valid(j) && await _sourceCurrent(sql,row);
  }

  Future<bool> finish(
    QqSingingTicket t,
    String token, {
    required bool delivered,
    required String receipt,
    bool uncertain = false,
    String reason = '',
    Future<void> Function(DatabaseExecutor)? onDelivered,
  }) async {
    if (delivered && receipt.trim().isEmpty) {
      throw ArgumentError('missing group voice receipt');
    }
    if (await _currentScope() != t.scope) return false;
    final device = await db.ensureDeviceId();
    return (await db.database).transaction((txn) async {
      final row = await _get(txn, t.scope, t.id);
      if (row == null ||
          row.state != 'sending' ||
          row.token != token ||
          row.messageId != t.messageId ||
          !await _authority(txn, row, device)) {
        return false;
      }
      if (delivered && onDelivered != null) await onDelivered(txn);
      await _put(
        txn,
        row.withFields({
          'state': delivered
              ? 'sent'
              : uncertain
              ? 'uncertain'
              : 'failed',
          'receipt': delivered ? receipt : '',
          'reason': reason,
        }),
      );
      return true;
    });
  }

  Future<String> contextForApproval(String approvalId) async {
    const prefix = 'qq-song-approval-';
    if (!approvalId.startsWith(prefix)) return '';
    const unknown = '这首翻唱来自 QQ 点歌申请；原群尚无可核实的送达回执。';
    final scope = await _currentScope();
    if (scope.isEmpty) return unknown;
    final sql = await db.database;
    final row = await _get(sql, scope, approvalId.substring(prefix.length));
    if (row == null || !await _authority(sql, row, await db.ensureDeviceId())) {
      return unknown;
    }
    final fact = switch (row.state) {
      'sent' when row.receipt.isNotEmpty => '原群已确认接收这条歌曲语音。',
      'failed' => '向原群发送失败，可以等群友再次点歌。',
      'uncertain' => '上次发送的回执不明，尚不能确认送达。',
      _ => '还没有原群送达回执。',
    };
    return 'QQ群点歌申请（群名：${row.where}）。$fact';
  }

  Future<bool> noticeCurrent(QqSingingTicket t) async {
    if (await _currentScope() != t.scope) return false;
    final sql = await db.database,
        device = await db.ensureDeviceId(),
        r = await _get(sql, t.scope, t.id);
    return r != null &&
        r.state == 'pending' && await _sourceCurrent(sql,r) &&
        !r.notified &&
        await _authority(sql, r, device);
  }

  Future<bool> saveNotice(
    QqSingingTicket t,
    ChatMessage message,
    BrainWorkFence fence,
    Future<bool> Function(DatabaseExecutor) guard,
  ) async {
    if (await _currentScope() != t.scope) return false;
    final device = await db.ensureDeviceId();
    return (await db.database).transaction((txn) async {
      final r = await _get(txn, t.scope, t.id);
      if (r == null ||
          r.state != 'pending' ||
          r.notified || !await _sourceCurrent(txn,r) ||
          !await fence.matches(txn) ||
          !await _authority(txn, r, device) ||
          !await guard(txn)) {
        return false;
      }
      await ConversationSourceStore.insertMessage(
        txn,
        message.toDb(),
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      await _put(txn, r.withFields({'notified': true}));
      return true;
    });
  }

  Future<void> decline(QqSingingTicket t) async {
    if (await _currentScope() != t.scope) throw const BrainWorkInvalidated();
    final device = await db.ensureDeviceId();
    await (await db.database).transaction((txn) async {
      final row = await _get(txn, t.scope, t.id);
      if (row == null ||
          row.state != 'pending' ||
          !await _authority(txn, row, device)) {
        throw const BrainWorkInvalidated();
      }
      await _put(txn, row.withFields({'state': 'declined'}));
    });
  }

  Future<void> approve(
    QqSingingTicket t,
    SingingService service, {
    SingingRequest? selected,
  }) async {
    if (await _currentScope() != t.scope) throw const BrainWorkInvalidated();
    final device = await db.ensureDeviceId();
    await service.initialize();
    final approved = await (await db.database).transaction((txn) async {
      final r = await _get(txn, t.scope, t.id);
      if (r == null ||
          !{'pending', 'approved'}.contains(r.state) || r.messageId!=t.messageId ||
          !await _sourceCurrent(txn,r) || !await _authority(txn, r, device)) {
        throw const BrainWorkInvalidated();
      }
      if (r.state == 'pending') {
        final rendition = selected ?? r.request;
        SingingService.validatedLink(rendition, r.approvalId);
        final signature = QqSingingTicket.signatureFor(rendition);
        String render = r.approvalId;
        if (!rendition.forceNew && service.modelIdentity.isNotEmpty) {
          for (final other in await _rows(
            txn,
            t.scope,
            index: _renditionPrefix(t.scope, signature),
          )) {
            if (other.id == r.id || other.renditionSignature != signature ||
                other.model != service.modelIdentity ||
                !await _authority(txn, other, device)) {
              continue;
            }
            final j = service.forRequest(other.renderRequest);
            if (j == null && !other.dispatched ||
                j != null && j.active && j.modelIdentity == other.model) {
              render = other.renderRequest;
              break;
            }
          }
        }
        final approved = r.withFields({
          'state': 'approved',
          'rendition': QqSingingTicket.encodeRequest(rendition),
          'renditionSignature': signature,
          'renderRequest': render,
          'model': service.modelIdentity,
        });
        await _put(txn, approved);
        return approved;
      }
      return r;
    });
    await service.enqueueRequest(
      approved.rendition,
      requestId: approved.renderRequest,
      approvalGuard: (txn) async {
        final row = await _get(txn, t.scope, t.id);
        return row != null &&
            row.state == 'approved' && row.messageId==approved.messageId &&
            await _sourceCurrent(txn,row) &&
            row.renderRequest == approved.renderRequest &&
            row.renditionSignature == approved.renditionSignature &&
            await _currentScope() == row.scope &&
            await _authority(txn, row, device);
      },
    );
    await (await db.database).transaction((txn) async {
      final r = await _get(txn, t.scope, t.id);
      if (r != null && r.state == 'approved' && r.renderRequest == approved.renderRequest &&
          await _authority(txn, r, device)) {
        await _put(txn, r.withFields({'dispatched': true}));
      }
    });
  }
}
