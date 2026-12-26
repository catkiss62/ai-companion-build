import 'dart:convert';
import 'dart:io';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_singing_intent.dart';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/qq_singing_cleanup.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/features/singing/qq_singing_notice.dart';
import 'package:ai_companion_localfirst/features/singing/qq_singing_requests.dart';
import 'package:ai_companion_localfirst/features/singing/singing_request.dart';
import 'package:ai_companion_localfirst/features/singing/singing_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/singing_wave.dart';

class _SharedSinger extends SingingService {
  _SharedSinger(this.usedDb) : super(database: usedDb);
  final AppDatabase usedDb;
  final jobsByRequest = <String, SingingJob>{};
  int dispatchCount = 0;
  @override
  Future<void> initialize() async {}
  @override
  String get modelIdentity => 'installed-voice';
  @override
  SingingJob? forRequest(String id) => jobsByRequest[id];
  @override
  Future<SingingJob> enqueueRequest(
    SingingRequest r, {
    required String requestId,
    Future<bool> Function(DatabaseExecutor)? approvalGuard,
  }) async {
    final job = jobsByRequest.putIfAbsent(requestId, () {
      dispatchCount++;
      return SingingJob(
        id: SingingJob.idForRequest(requestId),
        requestId: requestId,
        scope: '',
        attempt: '00000000-0000-0000-0000-000000000001',
        title: r.title,
        aCappella: r.aCappella,
        createdAt: 1,
        status: 'running',
        modelIdentity: modelIdentity,
      );
    });
    await usedDb.setSetting(
      'singing_record_v1:${job.id}',
      jsonEncode(job.toMap()),
    );
    return job;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Directory root;
  late QqSingingRequests store;
  late int time;
  const request = SingingRequest('晴窗', aCappella: false);
  Future<QqSingingTicket> submit(
    String message, {
    String group = 'g',
    String requester = 'm',
    SingingRequest song = request,
  }) => store.submit(
    scope: 'bot',
    group: group,
    groupName: '测试群',
    requester: requester,
    requesterName: '群友甲',
    messageId: message,
    request: song,
    receivedAt: time++,
    conversationId: 'cid-$group',
  );
  Future<SingingJob> record(
    String title, {
    String artist = '',
    String id = 'old',
    bool dry = false,
    String mode = 'full',
  }) async {
    final j = SingingJob(
      id: SingingJob.idForRequest(id),
      requestId: id,
      scope: '',
      attempt: '00000000-0000-0000-0000-000000000001',
      title: title,
      sourceTitle: title,
      artist: artist,
      aCappella: dry,
      createdAt: 100,
      segmentMode: mode,
      status: 'completed',
      durationMs: 100,
    );
    final directory = await Directory(
      '${root.path}/singing/songs',
    ).create(recursive: true);
    await File(
      '${directory.path}/${j.id}.${j.attempt}.wav',
    ).writeAsBytes(testSingingWave());
    await db.setSetting('singing_record_v1:${j.id}', jsonEncode(j.toMap()));
    return j;
  }

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    root = await Directory.systemTemp.createTemp('qq-song-request');
    await db.setSetting('qq_master_enabled_v2', '1');
    store = QqSingingRequests(
      db,
      supportDirectory: () async => root,
      currentScope: () async => 'bot',
    );
    time = DateTime.now().millisecondsSinceEpoch;
  });
  tearDown(() async {
    await (await db.database).close();
    await root.delete(recursive: true);
  });
  test(
    'pending card stays quiet by default, independent of the group',
    () async {
      final t = await submit('m1'),
          duplicate = await submit('m1'),
          repeated = await submit('m2');
      expect(t.state, 'pending');
      expect(duplicate.id, t.id);
      expect(repeated.id, t.id);
      expect((await submit('m1')).state, 'superseded');
      final other = await submit('m3', group: 'other');
      expect(other.id, isNot(t.id));
      expect(await store.readyForScope('bot'), isEmpty);
      expect(store.publishNotices, isFalse);
      expect(await (await db.database).query('messages', where: "id LIKE 'qq-song-%'"), isEmpty);
      // Explicitly exercise the legacy deduplication path, never scheduled by default.
      int calls = 0;
      final delivery = QqSingingNotice(
        store,
        writer: (ticket, id, current) async {
          calls++;
          expect(await current(), isTrue);
          return ChatMessage(
            id: id,
            role: 'assistant',
            isProactive: true,
            content: '群友甲想听晴窗，要唱给她听吗？',
            createdAt: DateTime.now(),
          );
        },
      );
      expect(await delivery.deliver(repeated), isTrue);
      expect(await delivery.deliver(repeated), isTrue);
      expect(calls, 1);
      await store.decline(repeated);
      expect(await store.openForRequester('bot', 'g', 'm'), isEmpty);
      expect(
        (await store.openForRequester('bot', 'other', 'm')).single.id,
        other.id,
      );
      final dbh = await db.database;
      expect(
        await dbh.query(
          'settings',
          where: 'key LIKE ?',
          whereArgs: ['singing_record_v1:%'],
        ),
        isEmpty,
      );
    },
  );
  test(
    'exact file, segment and artist checks; same anchor has one send, failure retries on a fresh message',
    () async {
      final original = await record('晴窗', artist: '甲');
      final req = await submit('m1');
      expect(req.state, 'ready');
      expect(req.jobId, original.id);
      final wrongArtist = await submit(
        'm2',
        song: const SingingRequest('晴窗', aCappella: false, artist: '乙'),
      );
      final chorus = await submit(
        'm3',
        song: const SingingRequest(
          '晴窗',
          aCappella: false,
          segmentMode: 'chorus',
        ),
      );
      expect([wrongArtist.state, chorus.state], ['pending', 'pending']);
      final outcomes = await Future.wait([store.claim(req), store.claim(req)]);
      expect(outcomes.whereType<Object>(), hasLength(1));
      final token = outcomes.firstWhere((x) => x != null)!.token;
      expect(
        await store.finish(
          req,
          token,
          delivered: false,
          receipt: '',
          uncertain: true,
        ),
        isTrue,
      );
      expect((await submit('m1')).state, 'uncertain');
      expect(await store.readyForScope('bot'), isEmpty);
      final again = await submit('m4');
      final claim = (await store.claim(again))!;
      expect(
        await store.finish(req, token, delivered: true, receipt: 'wrong'),
        isFalse,
      );
      expect(
        await store.finish(
          again,
          claim.token,
          delivered: true,
          receipt: 'real',
        ),
        isTrue,
      );
      expect((await submit('m4')).state, 'sent');
      expect(await store.claim(again), isNull);
      final other = await submit('other', group: 'other');
      expect(other.group, 'other');
      await File(
        '${root.path}/singing/songs/${original.id}.${original.attempt}.wav',
      ).delete();
      expect(await store.claim(other), isNull);
      expect(await store.stateOf(other), 'unavailable');
      expect((await submit('again', group: 'other')).state, 'pending');
    },
  );
  test(
    'approval anchors the real App queue and completed job to the exact requester; restore stops old send',
    () async {
      final r = await submit('ask'),
          singer = SingingService(
            database: db,
            supportDirectory: () async => root,
            cacheDirectory: () async => root,
          );
      try {
        await store.approve(r, singer);
        await store.approve(r, singer);
        final dbh = await db.database;
        expect(
          await dbh.query('messages', where: 'id=?', whereArgs: [r.approvalId]),
          isEmpty,
        );
        expect(
          singer.forRequest(r.approvalId)?.status,
          'failed',
        ); // No local pack.
        expect(singer.forRequest(r.approvalId)?.notifyChat, isFalse);
        final j = await record('晴窗', id: r.approvalId);
        final rr = (await store.readyForScope('bot')).single;
        expect(rr.jobId, j.id);
        final send = (await store.claim(rr))!;
        expect(await store.isClaimCurrent(rr, send.token), isTrue);
        await db.setSetting(AppDatabase.videoRestoreScopeKey, 'restore');
        expect(await store.isClaimCurrent(rr, send.token), isFalse);
        expect(
          await store.finish(rr, send.token, delivered: true, receipt: 'late'),
          isFalse,
        );
        expect(await store.appTickets(), isEmpty);
      } finally {
        singer.dispose();
      }
    },
  );
  test('同名群申请另选翻唱不串单，重复点歌保留已确认音源', () async {
    final first = await submit('select-one');
    final second = await submit('select-two', group: 'other');
    final singer = _SharedSinger(db);
    const cover = SingingRequest('晴窗', aCappella: false,
        sourceLink: 'https://www.bilibili.com/video/BV17x411w7KC');
    try {
      await store.approve(first, singer, selected: cover);
      await store.approve(second, singer, selected: request);
      expect(singer.dispatchCount, 2);
      final repeated = await submit('select-again');
      expect(repeated.id, first.id);
      expect(repeated.request.sourceLink, isEmpty);
      expect(repeated.rendition.sourceLink, cover.sourceLink);
      expect(repeated.renderRequest, isNot(second.approvalId));
      expect(await (await db.database).query('messages', where: "id LIKE 'qq-song-%'"), isEmpty);
    } finally {
      singer.dispose();
    }
  });
  test(
    'two independent approvals for the same active rendition share one render and keep separate destinations',
    () async {
      final first = await submit('one');
      final second = await submit('two', group: 'other', requester: 'another');
      final singer = _SharedSinger(db);
      try {
        await Future.wait([
          store.approve(first, singer),
          store.approve(second, singer),
        ]);
        expect(singer.dispatchCount, 1);
        final tickets = await store.appTickets();
        expect(tickets.map((e) => e.renderRequest).toSet(), hasLength(1));
        expect(tickets.map((e) => e.group).toSet(), {'g', 'other'});
        await record('晴窗', id: tickets.first.renderRequest);
        final ready = await store.readyForScope('bot');
        expect(ready, hasLength(2));
        expect(ready[0].jobId, ready[1].jobId);
        final sent = (await store.claim(ready[0]))!;
        expect(
          await store.finish(
            ready[0],
            sent.token,
            delivered: true,
            receipt: 'ack',
          ),
          isTrue,
        );
        expect(
          await store.contextForApproval(ready[0].approvalId),
          contains('原群已确认接收'),
        );
        expect(
          await store.contextForApproval(ready[1].approvalId),
          contains('还没有'),
        );
      } finally {
        singer.dispose();
      }
    },
  );
  test(
    'expiring a reply window preserves request and forgetting its group clears every local route',
    () async {
      final x = await submit('a');
      await submit('b');
      await submit('c', group: 'other');
      expect(
        await store.readyForScope('bot', minReceivedAt: time + 1),
        isEmpty,
      );
      expect(await store.pendingNotices(), hasLength(2));
      final sql = await db.database;
      await sql.transaction((txn) => forgetQqSongRequests(txn, 'cid-g'));
      expect((await store.appTickets()).map((t) => t.group), ['other']);
      expect((await store.pendingNotices()).map((t) => t.group), ['other']);
      const pre = AppDatabase.qqSingingLocalPrefix;
      final keys = await sql.query(
        'settings',
        columns: ['key', 'value'],
        where: 'key>=? AND key<?',
        whereArgs: [pre, '$pre\u{10ffff}'],
      );
      expect(
        keys.any(
          (kv) =>
              kv['value'].toString().contains(x.id) ||
              kv['key'].toString().contains(x.id),
        ),
        isFalse,
      );
    },
  );
  test(
    'recording with two artists: name alone, full credits, one named performer',
    () async {
      final old = await record('晴窗', artist: '甲 / 乙');
      final singer = SingingService(
        database: db,
        supportDirectory: () async => root,
        cacheDirectory: () async => Directory('${root.path}/cache'),
      );
      try {
        for (final (id, artist) in [
          ('one', ''),
          ('two', '甲 / 乙'),
          ('three', '甲'),
        ]) {
          await db.insertMessage(
            ChatMessage(
              id: id,
              role: 'user',
              content: '再发《晴窗》',
              createdAt: DateTime.now(),
            ),
          );
          final replay = await singer.enqueueRequest(
            SingingRequest(
              '晴窗',
              artist: artist,
              aCappella: false,
              replayOnly: true,
            ),
            requestId: id,
          );
          expect(replay.status, 'completed');
          expect(replay.id, old.id);
          final ticket = await submit(
            'group-$id',
            song: SingingRequest('晴窗', artist: artist, aCappella: false),
          );
          expect(ticket.state, 'ready');
        }
      } finally {
        singer.dispose();
      }
    },
  );
  test(
    'failed no-model app job, same group same requester asks again',
    () async {
      final ask = await submit('ask');
      final singer = SingingService(
        database: db,
        supportDirectory: () async => root,
        cacheDirectory: () async => Directory('${root.path}/cache'),
      );
      try {
        await store.approve(ask, singer);
        final job = singer.forRequest(ask.approvalId)!;
        expect(job.status, 'failed');
        await store.readyForScope('bot');
        final list = (await store.appTickets()).single;
        final again = await submit('ask-again');
        expect(list.state, 'production_failed');
        expect(again.state, 'production_failed');
        expect(again.id, ask.id);
      } finally {
        singer.dispose();
      }
    },
  );
  for(final unknown in [true,false]){
    test('explicit original cannot inherit a shifted take on retry, uncertain=$unknown',()async{
      final song=await record('晴窗',id:'shifted');
      await db.setSetting('singing_record_v1:${song.id}',jsonEncode(song.update(pitchMode:'shift:4').toMap()));
      final shifted=await submit('old');
      final claim=(await store.claim(shifted))!;
      await store.finish(shifted,claim.token,delivered:false,receipt:'',uncertain:unknown);
      final natural=await submit('original',song:const SingingRequest('晴窗',aCappella:false,pitchSpecified:true));
      expect(natural.id,isNot(shifted.id));
      expect(natural.state,'pending');
      expect(natural.jobId,isEmpty);
      expect(await store.claim(natural),isNull);
      expect((await submit('old')).state,unknown?'uncertain':'failed');
    });
  }

  test('group controls remain attached to the complete outer instruction',(){
    QqSingingIntent? parse(String text)=>QqSingingIntent.fromRow({'role':'user','content':text,'mentioned':1});
    for(final text in ['点歌 https://music.163.com/song?id=12345，算了别唱了','唱 BV16s411C7Fm P2，先别唱',
        '点歌 BV16s411C7Fm，改成另一首','唱 BV16s411C7Fm，只想问问，不要唱','点歌 BV16s411C7Fm P2，算了']){
      expect(parse(text)?.cancel,isTrue,reason:text);
      expect(parse(text)?.request,isNull);
    }
    expect(parse('唱 BV16s411C7Fm P2，改唱《红豆》')?.request?.title,'红豆');
    expect(parse('唱 BV16s411C7Fm P2，视频是现场版')?.request?.sourceLink,contains('BV16s411C7Fm'));
    expect(parse('唱《算了》')?.request?.title,'算了');
    expect(parse('重发一下呗，点歌春日回声（现场版）')?.request?.replayOnly,isTrue);
    for(final q in ['唱到哪里了','唱一首歌要多久','唱好了就发给我','唱好了吗','还要多久']){
      expect(parse(q)?.status,isTrue,reason:q);
      expect(parse(q)?.request,isNull);
    }
  });

  test('群歌单和调号与歌名分开，原调优先，删掉后可以单点变调', () async {
    final original = await record('烂奇迹', id: 'base');
    final copy = await record('烂奇迹', id: 'copy');
    await db.setSetting('singing_record_v1:${copy.id}', jsonEncode(copy.update(pitchMode: 'shift:4').toMap()));
    final songs = await store.playableMenu();
    expect(songs.map((s) => s.versionTitle), containsAll(['烂奇迹','《烂奇迹》+4 半音']));
    final command = QqSingingIntent.fromRow({'role':'user','content':'唱首烂奇迹'})!.request!;
    expect((await submit('both',song:command)).jobId, original.id);
    await File('${root.path}/singing/songs/${original.id}.${original.attempt}.wav').delete();
    expect((await submit('only',requester:'another',song:command)).jobId, copy.id);
    expect((await store.playableMenu()).single.catalogTitles, contains('烂奇迹'));
    expect(QqSingingIntent.fromRow({'role':'user','content':'你唱首歌吧'})!.menu, isTrue);
    expect(QqSingingIntent.fromRow({'role':'user','content':'如果让你唱首歌，你会选哪一首？'}), isNull);
  });
  test('群和本机识别同一歌手加标题，不误用别的歌手或现场版', () async {
    final target = await record('红豆', artist: '王菲', id: 'original');
    await record('红豆', artist: '方大同', id: 'alternate');
    await record('红豆（现场版）', artist: '王菲', id: 'live');
    var i = 0;
    for (final text in ['唱首王菲红豆', '唱王菲的红豆', '点歌王菲《红豆》']) {
      final parsed = QqSingingIntent.fromRow({'role': 'user', 'content': text});
      i++;
      final ticket = await submit('credited-$i', requester: 'm$i', song: parsed!.request!);
      expect(ticket.jobId, target.id, reason: text);
      expect(ticket.state, 'ready');
    }
    for (final text in ['你唱到哪一步了？', '唱一首歌大概要多长时间？', '唱得怎么样了']) {
      final parsed = QqSingingIntent.fromRow({'role': 'user', 'content': text});
      expect(parsed?.status, isTrue, reason: text);
      expect(parsed?.request, isNull);
    }
  });
  test('群友按修改后的歌名点到原来的 B 站录音', () async {
    final song = await record('烂奇迹🌿上帝看完我的回忆，都忍不住落泪');
    await db.setSetting(
      'singing_record_v1:${song.id}',
      jsonEncode({
        ...song.toMap(),
        'sourceLink': 'https://www.bilibili.com/video/BV17x411w7KC',
        'recordingTitle': '烂奇迹',
      }),
    );
    final intent = QqSingingIntent.fromRow({
      'role': 'user',
      'mentioned': 1,
      'content': '唱一首烂奇迹',
    })!;
    final ticket = await submit('after-rename', song: intent.request!);
    expect(ticket.state, 'ready');
    expect(ticket.jobId, song.id);
    expect((await store.claim(ticket))?.job.displayTitle, '烂奇迹');
  });
  test('BV parts match the recording, not an old source alias', () async {
    const bv = 'BV1000000000';
    const page = 'https://www.bilibili.com/video/$bv';
    final p1 = await record('第一首', id: 'one');
    final p2 = await record('第二首', id: 'two');
    await db.setSetting(
      'singing_record_v1:${p1.id}',
      jsonEncode({...p1.toMap(), 'pageUrl': page, 'sourceLink': '$page?p=2'}),
    );
    await db.setSetting(
      'singing_record_v1:${p2.id}',
      jsonEncode({...p2.toMap(), 'pageUrl': '$page?p=2'}),
    );
    QqSingingIntent parse(String s) => QqSingingIntent.fromRow({
      'role': 'user',
      'mentioned': 1,
      'content': '唱 $s',
    })!;
    for (final input in ['$bv P2', '$bv?p=2', '$page?p=2']) {
      final t = await submit(input, song: parse(input).request!);
      expect(t.state, 'ready');
      expect(t.jobId, p2.id);
    }
    final conflict = parse('$page?p=2 P1');
    expect(conflict.request, isNull);
    expect(conflict.clarification, contains('只保留一个分 P'));
  });

  test('same member requests two NetEase links with different IDs', () async {
    SingingRequest parse(int id) => QqSingingIntent.fromRow({
      'role': 'user',
      'content': '点歌 https://music.163.com/song?id=$id',
    })!.request!;
    final a = await submit('one', song: parse(12345));
    final b = await submit('two', song: parse(67890));
    expect(a.id, isNot(b.id));
    expect(a.request.sourceLink, isNot(b.request.sourceLink));
    expect(a.description, isNot(b.description));
    expect(a.description, contains('12345'));
  });
  test(
    'group link parser keeps rendition options and declines unsupported sources',
    () {
      SingingRequest? parse(String text) =>
          QqSingingIntent.fromRow({'role': 'user', 'content': text})?.request;
      expect(parse('点歌 https://music.example.test/album'), isNull);
      final request = parse(
        '点歌 https://music.163.com/song?id=12345，只唱副歌，人声升八度，清唱',
      )!;
      expect(request.segmentMode, 'chorus');
      expect(request.pitchMode, 'octave');
      expect(request.aCappella, isTrue);
    },
  );
}
