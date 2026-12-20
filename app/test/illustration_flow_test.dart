import 'package:ai_companion_localfirst/core/agent/semantic_tool_route.dart';
import 'package:ai_companion_localfirst/core/stickers/sticker_reply_choice.dart';
import 'package:ai_companion_localfirst/core/phone/companion_album_search_policy.dart';
import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_planner.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_runner.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/illustration/illustration_client.dart';
import 'package:ai_companion_localfirst/core/illustration/illustration_cue.dart';
import 'package:ai_companion_localfirst/core/illustration/illustration_job.dart';
import 'package:ai_companion_localfirst/core/illustration/illustration_prompt.dart';
import 'package:ai_companion_localfirst/core/illustration/illustration_worker.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/companion_album.dart';
import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:ai_companion_localfirst/core/storage/companion_album_storage.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/features/illustration/illustration_settings_page.dart';
import 'package:archive/archive.dart';
import 'package:flutter/material.dart' show MaterialApp, TextField;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

const _plan = IllustrationPlan(
  style: 'cute',
  scene: 'at a rainy window, holding a cup',
  outfit: 'yellow raincoat',
  camera: 'medium shot, from above',
  description: '雨天窗边的插画',
);

Future<void> _expectAgentCanInspect(
  AppDatabase db,
  CompanionAlbumItem album,
) async {
  final sql = await db.database;
  final savedAt = album.savedAt!.millisecondsSinceEpoch;
  for (final fixture in [
    ('older-generated', 'saved', 0, -1000, 'generated'),
    ('newer-unrelated', 'saved', 0, 1000, 'landscape'),
    ('recent-deleted', 'soft_deleted', 0, 2000, 'generated'),
    ('recent-hidden', 'saved', 1, 3000, 'generated'),
  ]) {
    await sql.insert('companion_album_candidates', {
      'id': fixture.$1,
      'source_kind': 'fixture',
      'source_id': fixture.$1,
      'title': fixture.$1,
      'lifecycle_state': fixture.$2,
      'nsfw': fixture.$3,
      'created_at': savedAt + fixture.$4,
      'saved_at': savedAt + fixture.$4,
      'updated_at': savedAt + fixture.$4,
      'user_tags_json': jsonEncode([fixture.$5]),
    });
  }
  final runner = AgentToolRunner(db: db, android: AndroidBridge.instance);
  Future<AgentToolResult> run(String id, Map<String, String> arguments) async =>
      (await runner.runPlan(
        AgentToolPlan(
          calls: [
            AgentToolCall(
              toolId: id,
              arguments: arguments,
              reasonTag: 'model_selected',
            ),
          ],
        ),
      )).single;
  final listed = await run('album.search', {
    'order': 'latest',
    'tag': 'generated',
  });
  final handle = 'phone:album:${album.id}';
  expect(listed.resultCount, 2);
  expect(listed.promptData, contains('creation_intent'));
  expect(listed.promptData, isNot(contains('recent-deleted')));
  expect(listed.promptData.indexOf(handle), greaterThanOrEqualTo(0));
  expect(
    listed.promptData.indexOf(handle),
    lessThan(listed.promptData.indexOf('older-generated')),
  );
  final thumbnail = await CompanionAlbumStorage(
    db: db,
  ).fileFor(album.thumbnailPath);
  final thumbnailBytes = await thumbnail.readAsBytes();
  var calls = 0;
  await http.runWithClient(
    () async {
      for (final target in [
        {'selection': 'latest', 'tag': 'generated'},
        {'handle': handle},
      ]) {
        final observed = await run('album.inspect', target);
        expect(
          observed.status,
          AgentToolStatus.succeeded,
          reason: observed.errorCode,
        );
        expect(observed.promptData, contains(handle));
        expect(observed.promptData, contains('白色方块'));
        expect(observed.promptData, isNot(contains(_plan.description)));
        expect(observed.attachments, isEmpty);
      }
      for (final id in ['recent-deleted', 'recent-hidden', 'older-generated']) {
        final unavailable = await run('album.inspect', {
          'handle': 'phone:album:$id',
        });
        expect(unavailable.status, AgentToolStatus.noResult);
      }
    },
    () => MockClient((request) async {
      calls++;
      final body = jsonDecode(request.body) as Map;
      final user = (body['messages'] as List).last as Map;
      final image = (user['content'] as List).first as Map;
      expect(
        (image['image_url'] as Map)['url'],
        'data:image/png;base64,${base64Encode(thumbnailBytes)}',
      );
      expect(request.body, isNot(contains(_plan.description)));
      return http.Response(
        jsonEncode({
          'choices': [
            {
              'message': {
                'content': jsonEncode({'summary': '画面里是白色方块'}),
              },
              'finish_reason': 'stop',
            },
          ],
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    }),
  );
  expect(calls, 2);
  expect(await db.allMediaBlobs(), hasLength(1));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();


  for(final status in [200,400,401,402,403,429,503]){
    test('AUD5 art mocked storage and retry $status', () async {
      final directory=await Directory.systemTemp.createTemp('art-fixture');
      final original=PathProviderPlatform.instance;
      PathProviderPlatform.instance=_Paths(directory.path);
      FlutterSecureStorage.setMockInitialValues({});
      final db=await AppDatabase.createForTesting(databaseFactoryFfi);
      try{
        await SecureConfig.instance.writeIllustration(const IllustrationConnection(
          baseUrl:'https://illustration.invalid',apiKey:'fixture',enabled:true,autonomous:false));
        final png=base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAFklEQVR4nGP8//8/AwMDEwMDAwMDAwAkBgMB/DXemwAAAABJRU5ErkJggg==');
        final seeds=<Object?>[];
        final worker=IllustrationWorker(db,client:IllustrationClient(clientFactory:()=>MockClient((r)async{
          final params=(jsonDecode(r.body) as Map)['parameters'] as Map;
          seeds.add(params['seed']);
          if(status!=200)return http.Response('failed',status);
          return http.Response.bytes(png,200);
        })));
        const intent='画一张雨天窗边的插画，只发给我，不要存到相册';
        final when=DateTime.now();
        final job=await db.createGenerationTurn(user:ChatMessage(id:'u',role:'user',content:intent,createdAt:when),
           assistantMessageId:'reply',model:'test',reasoningEffort:'high');
        final running=(await db.claimGenerationJob(job.id))!;
        const artJob=IllustrationJob(source:IllustrationSource.chat,ownerId:'reply',intent:intent,plan:_plan);
        final ready=await db.completeGenerationJobIfCurrent(jobId:running.id,runToken:running.runToken,
              assistant:ChatMessage(id:'reply',role:'assistant',content:'只发这一次',createdAt:when.add(const Duration(seconds:1))),illustration:artJob);
        await worker.drainOne();
        final raw=IllustrationJob.decode(await db.getSetting(artJob.key));
        final photos=await db.companionAlbumItems();
        final msg=await db.messageAttachmentsFor('reply');
        print('AUD5 art worker=$status ready=$ready calls=${seeds.length} uniqueSeed=${seeds.toSet().length} state=${raw?["state"]} error=${raw?["error"]} message=${msg.length} album=${photos.map((v)=>v.lifecycle).toList()}');
        if(status==200&&photos.isNotEmpty){
          final runner=AgentToolRunner(db:db,android:AndroidBridge.instance);
          for(final q in ['把相册里那张雨天窗边的插画发给我','把相册里那张你在雪山的自拍发给我','把相册里那张雪山的风景发给我','把相册里那张秋天窗边的照片发给我','把相册里红色跑车发给我']){
            final plan=AgentToolPlanner.routeLocally(q);
            final call=plan?.calls.firstOrNull;
            final query=call?.arguments['query']??q;
            final ranked=CompanionAlbumSearchPolicy.rank(query:query,items:photos);
            AgentToolResult? r;
            if(plan!=null&&call?.toolId=='album.image_send'){
              r=(await runner.runPlan(plan,userMessageId:'u',assistantMessageId:'candidate',latestUserText:q)).firstOrNull;
            }
            print('AUD5 art selection=$q route=${call?.toolId} query=$query rank=${ranked.firstOrNull?.score} confidence=${ranked.firstOrNull?.confidence} status=${r?.status} error=${r?.errorCode} prepared=${r?.attachments.length} pending=${r?.terminalCommitPending} source=${photos.first.title}/${photos.first.summary}');
          }
        }
      }finally{
        await db.closeForTesting();FlutterSecureStorage.setMockInitialValues({});
        PathProviderPlatform.instance=original;
        if(await directory.exists())await directory.delete(recursive:true);
      }
    });
  }

  test('AUD5 art savegate',() {
    for(final text in ['帮我联网找一张海边风景图片发给我','帮我联网找一张海边风景图片发给我，只发不保存','找张蓝鲸图片发给我，不要收藏','把你保存过的海边照片发给我','把你存过的海边照片发给我','上次我让你保存的那张图片好漂亮','先别保存海边风景图片','帮我找张海边图片保存','把相册里那张海边照片发给我','把相册里那张海边照片先别发','把这张图发给我，别保存']){
      String plan(SemanticToolRoute semantic)=>AgentToolPlanner.routeForTurn(text,semantic)?.calls.map((c)=>c.toolId).join(',')??'-';
      print('AUD5 art savegate=$text local=${plan(const SemanticToolRoute())} modelNone=${plan(const SemanticToolRoute(available:true))}');
    }
    for(final selection in ['<sticker_choice>only:s1</sticker_choice>','<sticker_choice>none</sticker_choice>','<sticker_choice>only:s1','<sticker_choice>only:s1</sticker_choice><sticker_choice>only:s2</sticker_choice>']){
      final value=StickerReplyChoice.parse(selection);
      print('AUD5 art sticker=${selection.length} mode=${value.mode} value=${value.id} visible=${StickerReplyChoice.visible("文字$selection")}');
    }
  });
  test('free camera and outfit override old framing without losing style', () {
    final prompt = IllustrationPrompt.compose(_plan);
    expect(prompt.positive, contains('artist:fuzichoco'));
    expect(prompt.positive, contains('1.5::artist:chen_bin::'));
    expect(prompt.positive, contains('yellow raincoat'));
    expect(prompt.positive, endsWith('medium shot, from above'));
    expect(prompt.positive, isNot(contains('close-up')));
    expect(prompt.positive, isNot(contains('full body')));
    expect(prompt.positive, isNot(contains('maid dress')));
    expect(prompt.positive, contains('cetacean tail'));
    expect(prompt.positive.split(', '), contains('nsfw'));
    expect(prompt.negative.split(', '), isNot(contains('nsfw')));
    expect(IllustrationCue.visible('好呀<illust'), '好呀');
    expect(IllustrationCue.visible('好呀<illustrate>一杯茶</illustrate>'), '好呀');
    expect(IllustrationCue.explicitRequest('别画一张了'), isFalse);
    expect(IllustrationCue.explicitRequest('给我画一张海边'), isTrue);
  });

  test(
    'recognizes a styled picture request while leaving album lookup alone',
    () {
      expect(IllustrationCue.explicitRequest('那你来张可爱画风的，吃布丁的图'), isTrue);
      expect(IllustrationCue.explicitRequest('再来一张Q版的，捧着布丁'), isTrue);
      expect(IllustrationCue.explicitRequest('现在呢？再试试生成张q版的'), isTrue);
      expect(IllustrationCue.explicitRequest('画个自拍'), isTrue);
      expect(IllustrationCue.explicitRequest('来个自拍'), isTrue);
      expect(IllustrationCue.explicitRequest('来个自拍教程'), isFalse);
      expect(IllustrationCue.requestsNewSelfie('把刚才那张自拍再发一次'), isFalse);
      expect(IllustrationCue.requestsNewSelfie('别来个自拍了'), isFalse);
      expect(IllustrationCue.explicitRequest('来张相册里的可爱画风图'), isFalse);
      expect(IllustrationCue.explicitRequest('如果来张可爱画风的图会怎样'), isFalse);
      expect(IllustrationCue.explicitRequest('不要来张Q版的图了'), isFalse);
    },
  );

  const connection = IllustrationConnection(
    baseUrl: 'https://illustration.fixture.test',
    apiKey: 'fixture-key',
  );
  const testPrompt = IllustrationPrompt('quiet blue ocean', 'watermark');
  test(
    'legacy image connections keep credentials and use the original model',
    () {
      for (final key in <Object?>[null, ' ', 3]) {
        final legacy = IllustrationConnection.decode(
          jsonEncode({
            'key': connection.apiKey,
            'url': connection.baseUrl,
            'enabled': true,
            'autonomous': true,
            'diary': true,
            if (key != null) 'model': key,
          }),
        );
        expect(legacy.model, 'nai-diffusion-4-5-full');
        expect(legacy.active && legacy.autonomous && legacy.diary, isTrue);
        expect(legacy.sameTarget(connection), isTrue);
      }
    },
  );

  testWidgets(
    'image settings load and reset a model without saving the draft',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({
        'illustration_connection_v1': const IllustrationConnection(
          model: 'fixture-v2',
        ).encode(),
      });
      await tester.pumpWidget(
        const MaterialApp(home: IllustrationSettingsPage()),
      );
      await tester.pumpAndSettle();
      final field = find.byWidgetPredicate(
        (widget) =>
            widget is TextField && widget.decoration?.labelText == '生图模型',
      );
      expect(tester.widget<TextField>(field).controller!.text, 'fixture-v2');
      await tester.enterText(field, 'draft-model');
      await tester.tap(find.byTooltip('恢复默认模型'));
      await tester.pump();
      expect(
        tester.widget<TextField>(field).controller!.text,
        IllustrationConnection.defaultModel,
      );
      expect(
        (await SecureConfig.instance.readIllustration()).model,
        'fixture-v2',
      );
    },
  );

  test(
    'custom image model survives save, gets trimmed and has no fallback',
    () async {
      const edited = IllustrationConnection(
        baseUrl: 'https://illustration.fixture.test',
        apiKey: 'fixture-key',
        model: '  custom-model/XL  ',
      );
      final restored = IllustrationConnection.decode(edited.encode());
      expect(restored.model, 'custom-model/XL');
      expect(restored.sameTarget(edited), isTrue);
      expect(restored.sameTarget(connection), isFalse);
      final models = <Object?>[];
      final client = IllustrationClient(
        clientFactory: () => MockClient((request) async {
          models.add((jsonDecode(request.body) as Map)['model']);
          return http.Response('unsupported model', 422);
        }),
      );
      await expectLater(
        client.generate(restored, testPrompt, seed: 1),
        throwsA(
          isA<IllustrationFailure>().having(
            (e) => e.requestRejected,
            'requestRejected',
            true,
          ),
        ),
      );
      expect(models, ['custom-model/XL']);
    },
  );

  testWidgets('relay accepts an image after the old 50-second limit', (
    tester,
  ) async {
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jfnQAAAAASUVORK5CYII=',
    );
    final client = IllustrationClient(
      clientFactory: () => MockClient((_) async {
        await Future<void>.delayed(const Duration(seconds: 55));
        return http.Response.bytes(png, 200);
      }),
    );
    final result = client.generate(connection, testPrompt, seed: 1);
    await tester.pump(const Duration(seconds: 55));
    expect((await result).bytes, png);
  });

  testWidgets('relay terminates a stalled image request at its deadline', (
    tester,
  ) async {
    final client = IllustrationClient(
      clientFactory: () => MockClient((_) async {
        await Future<void>.delayed(const Duration(seconds: 121));
        return http.Response('', 503);
      }),
    );
    final result = expectLater(
      client.generate(connection, testPrompt, seed: 1),
      throwsA(
        isA<IllustrationFailure>().having(
          (error) => error.code,
          'code',
          'timeout',
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 121));
    await result;
  });

  test('relay keeps HTTP errors distinct from a malformed image', () async {
    for (final (status, code) in [
      (400, 'http_400'),
      (503, 'http_503'),
      (200, 'invalid_image'),
    ]) {
      final client = IllustrationClient(
        clientFactory: () => MockClient(
          (_) async => http.Response('fixture error body', status),
        ),
      );
      await expectLater(
        client.generate(connection, testPrompt, seed: 1),
        throwsA(
          isA<IllustrationFailure>().having(
            (error) => error.code,
            'code',
            code,
          ),
        ),
      );
    }
  });

  test(
    'App only adds nsfw for the two requested styles and QQ always excludes it',
    () {
      for (final style in IllustrationPlan.styles) {
        final plan = IllustrationPlan(
          style: style,
          scene: 'by a window',
          description: '窗边',
        );
        final app = IllustrationPrompt.compose(plan);
        final qq = IllustrationPrompt.compose(plan, generalAudience: true);
        final changed = const {'cute', 'mature'}.contains(style);
        expect(
          app.positive.split(', ').contains('nsfw'),
          changed,
          reason: style,
        );
        expect(
          app.negative.split(', ').contains('nsfw'),
          !changed,
          reason: style,
        );
        expect(qq.positive.split(', '), isNot(contains('nsfw')), reason: style);
        expect(
          qq.negative.split(', ').where((tag) => tag == 'nsfw'),
          hasLength(1),
          reason: style,
        );
      }
    },
  );

  test(
    'explicit album visit exposes inspection if semantic routing missed it',
    () {
      final definitions = AgentToolPlanner.nativeToolDefinitionsFor(
        '笨，去相册看嘛',
        semanticReadAuthoritative: true,
      );
      final names = definitions.map(
        (entry) => (entry['function'] as Map)['name'],
      );
      expect(names, containsAll(['album_search', 'album_inspect']));
      expect(names, isNot(contains('album_image_send')));
      expect(AgentToolPlanner.nativeToolDefinitionsFor('抱抱我'), isEmpty);
      expect(AgentToolPlanner.nativeToolDefinitionsFor('不要去相册看'), isEmpty);
    },
  );

  test(
    'self-image tag depends on identity independently of style or outfit',
    () {
      expect(_plan.depictsCompanion, isTrue);
      final data = _plan.toJson();
      for (final (fields, expected) in [
        ({'style': 'free', 'subject': 'self'}, true),
        ({'style': 'free', 'subject': 'other'}, false),
        ({'subject': 'unknown'}, false),
        ({'appearance': 'red hair'}, false),
      ]) {
        expect(
          IllustrationPlan.fromJson({...data, ...fields})!.depictsCompanion,
          expected,
        );
      }
    },
  );

  test(
    'chat and diary share bytes after one retry, and diary pins them',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'illustration-flow-',
      );
      final previousPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(directory.path);
      FlutterSecureStorage.setMockInitialValues({
        'deepseek_api_key': 'vision-fixture',
      });
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      try {
        await SecureConfig.instance.writeIllustration(
          const IllustrationConnection(
            baseUrl: 'https://illustration.invalid',
            apiKey: 'fixture',
            model: 'chat-and-diary',
            enabled: true,
            diary: true,
          ),
        );
        final png = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAFklEQVR4nGP8//8/AwMDEwMDAwMDAwAkBgMB/DXemwAAAABJRU5ErkJggg==',
        );
        final archive = Archive()
          ..addFile(ArchiveFile('picture.png', png.length, png));
        final zipped = ZipEncoder().encode(archive);
        final seeds = <Object?>[];
        var status = 200;
        final worker = IllustrationWorker(
          db,
          client: IllustrationClient(
            clientFactory: () => MockClient((request) async {
              expect(request.url.path, '/ai/generate-image');
              expect(request.headers['authorization'], 'Bearer fixture');
              final body = jsonDecode(request.body) as Map;
              expect(body['model'], 'chat-and-diary');
              final parameters = body['parameters'] as Map;
              expect(parameters['n_samples'], 1);
              expect(body['input'], contains('medium shot, from above'));
              seeds.add(parameters['seed']);
              if (status != 200) return http.Response('failed', status);
              if (seeds.length == 1) return http.Response('unavailable', 503);
              return http.Response.bytes(zipped, 200);
            }),
          ),
        );

        final now = DateTime.now();
        final turn = await db.createGenerationTurn(
          user: ChatMessage(
            id: 'u',
            role: 'user',
            content: '画一张图',
            createdAt: now,
          ),
          assistantMessageId: 'reply',
          model: 'deepseek-flash',
          reasoningEffort: 'high',
        );
        final claimed = (await db.claimGenerationJob(turn.id))!;
        const chat = IllustrationJob(
          source: IllustrationSource.chat,
          ownerId: 'reply',
          intent: '画插画',
          plan: _plan,
        );
        expect(
          await db.completeGenerationJobIfCurrent(
            jobId: claimed.id,
            runToken: claimed.runToken,
            assistant: ChatMessage(
              id: 'reply',
              role: 'assistant',
              content: '我来画',
              createdAt: now,
            ),
            illustration: chat,
          ),
          isTrue,
        );
        expect((await db.messageById('reply'))!.attachments, isEmpty);
        await worker.drainOne();
        final attachment = (await db.messageAttachmentsFor('reply')).single;
        expect(seeds, hasLength(2));
        expect(seeds[0], seeds[1]);
        expect(attachment.visionCompleted, isFalse);
        expect((await db.messageById('reply'))!.content, '我来画');
        expect(
          (await db.companionAlbumItems()).single.tags,
          containsAll(['generated', 'anime', 'self_image']),
        );
        await db.setCompanionAlbumTags(
          chat.key,
          tags: ['generated', 'self_image'],
        );

        const diary = IllustrationJob(
          source: IllustrationSource.diary,
          ownerId: 'diary:today',
          intent: '日记插画',
          plan: _plan,
        );
        await db.setSetting(
          IllustrationJob.diaryEntriesKey,
          jsonEncode([
            {'id': diary.ownerId, 'body': '我的日记'},
            {'id': 'diary:next', 'body': '下一篇日记'},
            {'id': 'diary:rejected', 'body': '模型不存在'},
            {'id': 'diary:changed', 'body': '已切换接口'},
          ]),
        );
        await diary.admit(await db.database);
        await worker.drainOne();
        final blobs = await db.allMediaBlobs();
        expect(blobs, hasLength(1));
        expect(blobs.single.albumRefCount, 1);
        final album = (await db.companionAlbumItems()).single;
        expect(album.id, chat.key);
        expect(album.blobId, attachment.blobId);
        expect(album.categorySource, 'user');
        expect(
          album.tags,
          containsAll(['generated', 'diary', 'anime', 'self_image']),
        );
        await _expectAgentCanInspect(db, album);
        expect(
          await db.getSetting(
            '${IllustrationJob.diaryMediaPrefix}${diary.ownerId}',
          ),
          attachment.blobId,
        );
        await db.deleteCompanionAlbumItem(album.id);
        await db.deleteAttachmentMessage('reply');
        expect(await db.takeUnreferencedMediaBlobs(), isEmpty);

        const failing = IllustrationJob(
          source: IllustrationSource.diary,
          ownerId: 'diary:next',
          intent: '另一张',
          plan: _plan,
        );
        status = 503;
        await failing.admit(await db.database);
        await worker.drainOne();
        await worker.drainOne();
        final failed = IllustrationJob.decode(await db.getSetting(failing.key));
        expect(failed?['state'], 'failed');
        expect(failed?['attempts'], 2);
        expect(seeds, hasLength(5));
        const rejected = IllustrationJob(
          source: IllustrationSource.diary,
          ownerId: 'diary:rejected',
          intent: '试用新模型',
          plan: _plan,
        );
        status = 400;
        await rejected.admit(await db.database);
        await worker.drainOne();
        final invalid = IllustrationJob.decode(
          await db.getSetting(rejected.key),
        );
        expect(invalid?['error'], 'http_400');
        expect(invalid?['attempts'], 1);
        expect(seeds, hasLength(6));
        const changed = IllustrationJob(
          source: IllustrationSource.diary,
          ownerId: 'diary:changed',
          intent: '未完成的任务',
          plan: _plan,
        );
        await db.setSetting(
          changed.key,
          jsonEncode({
            ...changed.initial(),
            'attempts': 1,
            'request_config_revision': 'previous',
          }),
        );
        await worker.drainOne();
        final stopped = IllustrationJob.decode(
          await db.getSetting(changed.key),
        );
        expect(stopped?['error'], 'configuration_changed');
        expect(seeds, hasLength(6));
        expect(
          await db.getSetting(IllustrationJob.diaryEntriesKey),
          contains('下一篇日记'),
        );
      } finally {
        await db.closeForTesting();
        PathProviderPlatform.instance = previousPaths;
        await directory.delete(recursive: true);
      }
    },
  );
}
