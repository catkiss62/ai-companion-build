import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:ai_companion_localfirst/features/singing/singing_chat_delivery.dart';
import 'package:ai_companion_localfirst/features/singing/singing_chat_records.dart';
import 'package:ai_companion_localfirst/features/singing/singing_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/singing_wave.dart';

class _LocalHttp extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Directory root;
  late SingingJob song;
  late SingingChatRecords records;
  ChatMessage msg(String id, String role, String text) =>
      ChatMessage(id: id, role: role, content: text, createdAt: DateTime.now());
  Future<void> save(SingingJob value) =>
      db.setSetting('singing_record_v1:${value.id}', jsonEncode(value.toMap()));

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    root = await Directory.systemTemp.createTemp('companion-singing-chat');
    records = SingingChatRecords(db, support: () async => root);
    const request = 'singing-test-request';
    const attempt = '00000000-0000-0000-0000-000000000001';
    final id = SingingJob.idForRequest(request);
    final out = await Directory(
      '${root.path}/singing/songs',
    ).create(recursive: true);
    final audio = await File(
      '${out.path}/$id.$attempt.wav',
    ).writeAsBytes(testSingingWave());
    song = SingingJob(
      id: id,
      requestId: request,
      attempt: attempt,
      createdAt: DateTime.now().millisecondsSinceEpoch,
      scope: '',
      title: '西风颂',
      artist: '演唱者',
      aCappella: false,
      durationMs: 100,
      status: 'completed',
      outputPath: audio.path,
      notifyChat: true,
      modelName: '可爱',
    );
    await db.insertMessage(msg(request, 'user', '唱一首《西风颂》'));
    await save(song);
  });
  tearDown(() async {
    await db.closeForTesting();
    await root.delete(recursive: true);
  });

  for (final t in <String,String>{
    'good':'《西风颂》已经唱好了，点开卡片听听。',
    'waiting':'《西风颂》还没唱好，你再等等。',
    'failed':'没找到《西风颂》的音源，这次没能唱成。',
    'other':'《小星星》已经唱好了，给你听听。',
    'partial':'《西风颂》的副歌唱好了，来听听。',
    'partialWrong':'整首已经唱好了，给你听。',
    'partialSynonym':'《西风颂》完整版录制完成，点开听听。',
    'partialNeg':'没有录整首，只给你唱了副歌。',
    'changed':'《西风颂》录好了，给你听。',
    'cancelled':'唱好啦。',
    'mix':'清唱版《西风颂》已经录好，给你听。'
  }.entries) {
    test('AUD7 delivery facts ${t.key}',() async {
      final job=t.key.startsWith('partial')?song.update(segmentMode:'chorus',segmentStartMs:0,segmentEndMs:100):song;
      await save(job);
      var requests=0,invalid=false;
      final delivery=SingingChatDelivery(db,writer:(entry,id,valid) async{
        requests++;
        if(t.key=='changed')await save(entry.update(recordingTitle:'新标题',artist:'新署名'));
        if(t.key=='cancelled')await save(entry.update(status:'cancelled'));
        return msg(id,'assistant',t.value);
      });
      try {await delivery.run(job);await delivery.run(job);}on FormatException {invalid=true;}
      final saved=await db.messageById(SingingChatRecords.deliveryId(job));
      final marked=(await db.getSetting(SingingChatRecords.deliveredKey(job)))?.isNotEmpty==true;
      print('AUD7 sing delivery=${t.key} requests=$requests posted=${saved!=null} marked=$marked rejected=$invalid offered=${SingingChatRecords.offersRecording(job,t.value)}');
    });
  }
  for (final t in <String,String>{
    'good':'《西风颂》唱好啦，给你听。',
    'future':'等我找到音源之后，再唱给你听。',
    'no':'这次没唱完，所以没法给你听。',
    'ambiguous':'可以给我听听原唱吗？',
    'unrelated':'刚刚那首《小星星》真好听，来听听。',
    'wait':'还没唱好，先等一下。'
  }.entries) {
    test('AUD7 ordinary acknowledgment ${t.key}',() async{
      final initial=await records.acknowledgement(song.requestId);
      await SingingChatRecords.commitTurn(await db.database,'audit-ack',initial,t.value);
      final marked=(await db.getSetting(SingingChatRecords.deliveredKey(song)))?.isNotEmpty==true;
      var follow=0;
      final d=SingingChatDelivery(db,writer:(_,id,_) async{
        follow++;
        return msg(id,'assistant','《西风颂》唱好啦，在卡片里。');
      });
      await d.run(song);
      print('AUD7 sing ack=${t.key} can=${initial.canDeliver} marked=$marked follow=$follow');
    });
  }
  test('AUD7 catalog labels used for a question',() async{
    final selection=song.update(status:'awaiting_confirmation',outputPath:'',localChoices:['a','b'],
      error:'想听哪一个？1. 《西风颂》 · 清唱；2. 《西风颂》 · 带伴奏');
    for(final q in ['想听哪一个？1. 《西风颂》 · 清唱；2. 《西风颂》 · 带伴奏','想听哪一个？2. 《西风颂》 · 清唱；1. 《西风颂》 · 带伴奏','想听哪一个？1. 《西风颂》 · 带伴奏；2. 《西风颂》 · 清唱','想听哪一个？《西风颂》 · 清唱；《西风颂》 · 带伴奏']){
      print('AUD7 sing labels=$q accepted=${SingingChatRecords.asks(selection,q)}');
    }
  });

  test(
    'actual App final writer sends real facts and stores its returned words',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'test'});
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final requests = <Map>[];
        server.listen((request) async {
          requests.add(
            jsonDecode(await utf8.decoder.bind(request).join()) as Map,
          );
          request.response.headers.set(
            'content-type',
            'text/event-stream; charset=utf-8',
          );
          final delta = jsonEncode({
            'choices': [
              {
                'delta': {'content': '西风颂唱好啦，在卡片里等你听。'},
                'finish_reason': 'stop',
              },
            ],
          });
          request.response.write('data: $delta\n\ndata: [DONE]\n\n');
          await request.response.close();
        });
        try {
          await SecureConfig.instance.writeEndpoint(
            'http://127.0.0.1:${server.port}/v1/chat/completions',
          );
          expect(
            await SingingChatDelivery(db).run(song),
            SingingDeliveryResult.finished,
          );
          expect(requests, hasLength(1));
          final facts = (requests.single['messages'] as List)
              .where(
                (m) =>
                    m['role'] == 'system' &&
                    (m['content'] as String).contains('【App 点歌任务的最新事实】'),
              )
              .single['content'];
          expect(
            facts,
            allOf(
              contains('西风颂'),
              contains('"音源歌手":"演唱者"'),
              contains('"翻唱者":"你本人，用自己的声线演唱"'),
              contains('completed'),
              isNot(contains(song.modelName)),
              isNot(contains(song.outputPath)),
            ),
          );
          final message = await db.messageById(
            SingingChatRecords.deliveryId(song),
          );
          expect(message?.content, '西风颂唱好啦，在卡片里等你听。');
          expect(message?.proactiveIntent, 'singing_ready');
        } finally {
          await server.close(force: true);
        }
      }, _LocalHttp());
    },
  );

  test(
    'a source can resolve during bounded recognition wait; a slow source stays pending',
    () async {
      final queued = song.update(
        status: 'running',
        stage: '正在找歌',
        outputPath: '',
      );
      await save(queued);
      final update = Future<void>.delayed(
        const Duration(milliseconds: 30),
        () => save(queued.update(sourceTitle: '烂奇迹', stage: '正在准备音轨')),
      );
      final ack = await records.acknowledgement(
        song.requestId,
        waitForSource: const Duration(seconds: 1),
      );
      await update;
      expect(
        ack.prompt,
        allOf(contains(song.id), contains('烂奇迹'), contains('已经认出')),
      );

      await save(queued);
      final stillWaiting = await records.acknowledgement(
        song.requestId,
        waitForSource: const Duration(milliseconds: 20),
      );
      expect(stillWaiting.prompt, contains('识别结果尚未返回'));
      expect(stillWaiting.prompt, isNot(contains('获取本次音源失败')));
      await save(song);
      final done = await records.acknowledgement(song.requestId);
      expect(done.canDeliver, isTrue);
      await SingingChatRecords.commitTurn(
        await db.database,
        'first',
        done,
        '唱好啦，点开听听。',
      );
      expect(
        await db.getSetting(SingingChatRecords.deliveredKey(song)),
        'first',
      );
    },
  );

  test(
    'an actual source failure gets one update after an in-flight acknowledgement',
    () async {
      final queued = song.update(
        status: 'running',
        stage: '正在找歌',
        outputPath: '',
      );
      await save(queued);
      final first = await records.acknowledgement(song.requestId);
      final failed = queued.update(
        status: 'failed',
        stage: SingingChatRecords.sourceFailureStage,
        error: '这份录音需要会员权限。',
      );
      await save(failed);
      await SingingChatRecords.commitTurn(
        await db.database,
        'ack',
        first,
        '我在找这首。',
      );
      var delivered = 0;
      final delivery = SingingChatDelivery(
        db,
        writer: (job, id, current) async {
          delivered++;
          return msg(id, 'assistant', '这版需要会员权限，再给我个链接？');
        },
      );
      expect(await delivery.run(failed), SingingDeliveryResult.finished);
      expect(await delivery.run(failed), SingingDeliveryResult.finished);
      expect(delivered, 1);
      expect(
        SingingChatRecords.deliveryId(failed),
        startsWith('singing-source-help.'),
      );
      expect(
        SingingChatRecords.needsDelivery(failed.update(stage: '生成失败')),
        isFalse,
      );
      await db.setSetting(SingingChatRecords.deliveredKey(failed), '');
      final seen = await records.acknowledgement(song.requestId);
      const checking = '我去查一下版权，你先等我，马上唱。';
      await SingingChatRecords.commitTurn(
        await db.database,
        'checking',
        seen,
        checking,
      );
      expect(
        await db.getSetting(SingingChatRecords.deliveredKey(failed)),
        isEmpty,
      );
      expect(
        SingingChatRecords.reportsSourceFailure('这条链接我点不开，能再发一条吗？'),
        isTrue,
      );
      final vague = SingingChatDelivery(
        db,
        writer: (_, id, _) async => msg(id, 'assistant', checking),
      );
      await expectLater(vague.run(failed), throwsFormatException);
      await SingingChatRecords.commitTurn(
        await db.database,
        'first-failure',
        seen,
        '这份需要会员，换个链接？',
      );
      expect(await delivery.run(failed), SingingDeliveryResult.finished);
      expect(delivered, 1);
    },
  );

  test(
    'retrying the original acknowledgement preserves an earlier proactive delivery; a distinct replay still offers it',
    () async {
      final source = SingingChatRecords.deliveryId(song);
      final sql = await db.database;
      await SingingChatRecords.link(sql, source, song, delivered: true);
      final retry = await records.acknowledgement(song.requestId);
      expect(retry.alreadyAnnounced, isTrue);
      expect(retry.canDeliver, isFalse);
      expect(retry.prompt, contains('已经在聊天里告知'));
      await SingingChatRecords.commitTurn(sql, 'retry', retry, '唱好啦，给你听。');
      expect(
        await db.getSetting(SingingChatRecords.deliveredKey(song)),
        source,
      );
      final alias = 'replay';
      await db.setSetting(
        'singing_link_v1:${SingingJob.idForRequest(alias)}',
        song.id,
      );
      final replay = await records.acknowledgement(alias);
      expect(replay.alreadyAnnounced, isFalse);
      expect(replay.canDeliver, isTrue);
      await SingingChatRecords.commitTurn(sql, 'another', replay, '来，录音给你听。');
      expect(
        await db.getSetting(SingingChatRecords.deliveredKey(song)),
        source,
      );
    },
  );

  test('completed song is delivered once and on a different runner', () async {
    var writes = 0;
    Future<ChatMessage> writer(
      SingingJob j,
      String id,
      Future<bool> Function() current,
    ) async {
      expect(await current(), isTrue);
      writes++;
      return msg(id, 'assistant', '西风颂唱好了，给你听。');
    }

    for (var i = 0; i < 2; i++) {
      expect(
        await SingingChatDelivery(db, writer: writer).run(song),
        SingingDeliveryResult.finished,
      );
    }
    expect(writes, 1);
    final id = SingingChatRecords.deliveryId(song);
    expect((await db.messageById(id))?.content, contains('西风颂'));
    expect(await db.getSetting(SingingChatRecords.deliveredKey(song)), id);
  });

  test(
    'turn immediately after acknowledgement reads actual file despite queued/running race',
    () async {
      final original = await db.messageById(song.requestId);
      final queued = song.update(status: 'queued', outputPath: '');
      await save(queued);
      final turn = await records.context(original!, null);
      expect(turn.prompt, contains('queued'));
      expect(turn.prompt, isNot(contains(song.outputPath)));
      final ack = msg('ordinary-ack', 'assistant', '收到，给我点时间。');
      await save(queued.update(status: 'running'));
      await db.insertMessage(ack);
      await SingingChatRecords.commitTurn(
        await db.database,
        ack.id,
        turn,
        ack.content,
      );
      await save(song);

      final feedback = msg('later', 'user', '不错不错，豪汀');
      expect(
        (await records.context(feedback, ack)).prompt,
        allOf(
          contains('completed'),
          contains('"翻唱者":"你本人，用自己的声线演唱"'),
          isNot(contains(song.modelName)),
        ),
      );
      expect(
        (await records.context(msg('other', 'user', '那首诗叫什么？'), ack)).prompt,
        isEmpty,
      );
      expect(
        (await records.context(msg('other', 'user', '今天天气真不错'), ack)).prompt,
        isEmpty,
      );
      expect(
        (await records.context(
          feedback,
          msg('different', 'assistant', '晚安'),
        )).prompt,
        isEmpty,
      );
      await File(song.outputPath).delete();
      expect(
        (await records.context(feedback, ack)).prompt,
        allOf(contains('没有可播放'), isNot(contains('completed'))),
      );
    },
  );

  test(
    'an ordinary acknowledgement with an existing card consumes delivery',
    () async {
      final turn = await records.context(
        (await db.messageById(song.requestId))!,
        null,
      );
      expect(turn.canDeliver, isTrue);
      await SingingChatRecords.commitTurn(
        await db.database,
        'initial-ack',
        turn,
        '好呀。',
      );
      expect(
        await db.getSetting(SingingChatRecords.deliveredKey(song)),
        isNull,
      );
      await SingingChatRecords.commitTurn(
        await db.database,
        'ordinary-delivery',
        turn,
        '西风颂给你。',
      );
      expect(
        await db.getSetting(SingingChatRecords.deliveredKey(song)),
        'ordinary-delivery',
      );
      await SingingChatDelivery(
        db,
        writer: (_, _, _) => throw StateError('duplicate'),
      ).run(song);
      expect(await db.messageById(SingingChatRecords.deliveryId(song)), isNull);
    },
  );

  test(
    'segment question shares the job but a title question cannot consume its receipt',
    () async {
      final titleQuestion = song.update(
        status: 'awaiting_confirmation',
        selectedTitle: '西风颂',
        outputPath: '',
      );
      final pending = song.update(
        status: 'awaiting_segment',
        segmentMode: 'chorus',
        outputPath: '',
      );
      await save(titleQuestion);
      await SingingChatDelivery(
        db,
        writer: (_, id, _) async => msg(id, 'assistant', '歌名是西风颂吗？'),
      ).run(titleQuestion);
      await save(pending);
      final deliver = SingingChatDelivery(
        db,
        writer: (_, id, _) async =>
            msg(id, 'assistant', '想唱哪段？给我起止时间，或者告诉我唱整首。'),
      );
      await deliver.run(pending);
      await deliver.run(pending);
      final id = SingingChatRecords.deliveryId(pending);
      expect(id, isNot(SingingChatRecords.deliveryId(titleQuestion)));
      expect(await db.getSetting(SingingChatRecords.deliveredKey(pending)), id);
      final question = await db.messageById(id);
      final unsure = msg('unsure', 'user', '可以');
      await db.insertMessage(unsure);
      expect(
        (await SingingChatRecords.previousTurn(
          await db.database,
          unsure.id,
        ))?.status,
        'awaiting_segment',
      );
      final facts = await records.context(unsure, question);
      expect(
        facts.prompt,
        allOf(contains('awaiting_segment'), contains('起止时间')),
      );
      expect(SingingChatRecords.asks(pending, '就是西风颂吗？'), isFalse);
      expect(
        (await records.context(
          msg('unrelated', 'user', '可以'),
          msg('new-turn', 'assistant', '现在休息一下？'),
        )).prompt,
        isEmpty,
      );
    },
  );

  test(
    'a clip records its actual source interval and vocal pitch, with one honest delivery',
    () async {
      final clip = song.update(
        segmentMode: 'chorus',
        segmentStartMs: 31250,
        segmentEndMs: 31350,
        pitchMode: 'octave',
        durationMs: 100,
      );
      await save(clip);
      final turn = await records.context(
        (await db.messageById(song.requestId))!,
        null,
      );
      expect(
        turn.prompt,
        allOf(
          contains('副歌'),
          contains('[31250,31350]'),
          contains('人声升八度'),
          contains('只对应所标片段'),
        ),
      );
      final wrongLength = clip.update(segmentEndMs: 31500);
      await save(wrongLength);
      final invalid = await records.context(
        (await db.messageById(song.requestId))!,
        null,
      );
      expect(invalid.prompt, contains('本机没有可播放的成品文件'));
      await SingingChatDelivery(
        db,
        writer: (_, _, _) => throw StateError('invalid clip'),
      ).run(wrongLength);
      expect(
        await db.messageById(SingingChatRecords.deliveryId(wrongLength)),
        isNull,
      );
      await save(clip);
      expect(
        SingingChatRecords.claimsFullRecording(clip, '还想让我把整首唱完吗？'),
        isFalse,
      );
      final wrong = SingingChatDelivery(
        db,
        writer: (_, id, _) async => msg(id, 'assistant', '整首歌都唱好了。'),
      );
      await expectLater(wrong.run(clip), throwsFormatException);
      expect(await db.messageById(SingingChatRecords.deliveryId(clip)), isNull);
      await SingingChatDelivery(
        db,
        writer: (_, id, _) async => msg(id, 'assistant', '这段副歌唱好啦，想听整首吗？'),
      ).run(clip);
      final reply = await db.messageById(SingingChatRecords.deliveryId(clip));
      expect(reply?.content, contains('副歌'));
      expect(
        (await records.context(msg('follow', 'user', '这是原调吗？'), reply)).prompt,
        contains('人声升八度'),
      );
      final historic = jsonDecode(
        SingingChatRecords.fact(song.update(modelName: '示例声线'), playable: true),
      );
      expect(historic['翻唱者'], contains('你本人'));
      expect(historic.values, isNot(contains('示例声线')));
      expect(historic['范围'], '整首');
      expect(historic['人声音高'], '原调');
      expect(historic['时长秒'], .1);
      expect(historic.containsKey('原录音区间毫秒'), isFalse);
      expect(
        jsonDecode(
          SingingChatRecords.fact(song.update(isPreview: true), playable: true),
        )['范围'],
        '试听片段',
      );
    },
  );

  for (final restore in [false, true]) {
    test(
      'new user or changed restore scope invalidates the late model reply (restore=$restore)',
      () async {
        final started = Completer<void>(), release = Completer<void>();
        final work = SingingChatDelivery(
          db,
          writer: (_, id, current) async {
            started.complete();
            await release.future;
            expect(await current(), isFalse);
            return msg(id, 'assistant', '迟到的正文');
          },
        ).run(song);
        await started.future.timeout(const Duration(seconds: 10));
        if (restore) {
          await db.setSetting(AppDatabase.videoRestoreScopeKey, 'restored');
        } else {
          await db.insertMessage(msg('new-user', 'user', '换个话题'));
        }
        release.complete();
        expect(await work, SingingDeliveryResult.wait);
        expect(
          await db.messageById(SingingChatRecords.deliveryId(song)),
          isNull,
        );
        expect(
          await db.getSetting(SingingChatRecords.deliveredKey(song)),
          isNull,
        );
      },
    );
  }

  test(
    'only a visible question binds the next answer and resetting the conversation detaches it',
    () async {
      final pending = song.update(
        status: 'awaiting_confirmation',
        selectedTitle: '烂奇迹',
        error: '你想唱《烂奇迹》吗？',
        outputPath: '',
      );
      await save(pending);
      final questionTurn = await records.context(
        (await db.messageById(song.requestId))!,
        null,
      );
      final vague = msg('vague', 'assistant', '还在找这首。');
      await db.insertMessage(vague);
      await SingingChatRecords.commitTurn(
        await db.database,
        vague.id,
        questionTurn,
        vague.content,
      );
      expect(
        await db.getSetting(SingingChatRecords.deliveredKey(pending)),
        isNull,
      );
      final late = msg('yes1', 'user', '好的');
      await db.insertMessage(late);
      expect(
        (await SingingChatRecords.previousTurn(
          await db.database,
          late.id,
        ))?.status,
        'pending_question',
      );
      expect(
        await SingingChatDelivery(
          db,
          writer: (_, id, _) async => msg(id, 'assistant', '你想唱《烂奇迹》吗？'),
        ).run(pending),
        SingingDeliveryResult.finished,
      );
      final answer = msg('yes2', 'user', '是的');
      await db.insertMessage(answer);
      expect(
        (await SingingChatRecords.previousTurn(
          await db.database,
          answer.id,
        ))?.status,
        'awaiting_confirmation',
      );
      await db.setSetting(
        'conversation_context_reset_at',
        '${answer.createdAt.millisecondsSinceEpoch + 1}',
      );
      expect(
        await SingingChatRecords.previousTurn(await db.database, answer.id),
        isNull,
      );
    },
  );

  test(
    'missing local WAV and legacy jobs cannot trigger unsolicited delivery',
    () async {
      final delivery = SingingChatDelivery(
        db,
        writer: (_, _, _) => throw StateError('no model call'),
      );
      await delivery.run(song.update(notifyChat: false));
      await File(song.outputPath).writeAsString('broken WAV data');
      await delivery.run(song);
      expect(await db.messageById(SingingChatRecords.deliveryId(song)), isNull);
    },
  );
}
