import 'dart:async';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/illustration/illustration_client.dart';
import 'package:ai_companion_localfirst/core/immersive/immersive_room_repository.dart';
import 'package:ai_companion_localfirst/core/immersive/room_art_engine.dart';
import 'package:ai_companion_localfirst/core/immersive/room_art_service.dart';
import 'package:ai_companion_localfirst/core/models/immersive_room.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

class _Planner implements DeepSeekClient {
  final inputs = <ArtMap>[];
  final entered = Completer<void>();
  Completer<void>? gate;
  bool empty = false;
  Future<ArtMap> _plan(Invocation call) async {
    final prompts = call.namedArguments[#messages] as List;
    final input = jsonDecode(prompts.last['content']) as ArtMap;
    inputs.add(input);
    if (!entered.isCompleted) entered.complete();
    await gate?.future;
    final start = input['start'];
    return {
      'scenes': [
        if (!empty) <String,dynamic>{
          'after':start, 'people':[<String,dynamic>{'id':'whale','slot':1,'type':'girl'}],
          'prompt':'Scene Composition: 1girl, solo, park; Character 1 Prompt: girl, smiling;',
        },
      ],
      'outfitChanges':[
        if (empty) <String,dynamic>{'after':start, 'id':'whale','clothes':['blue coat']},
      ],
    };
  }
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      invocation.memberName == #jsonCompletion ? _plan(invocation) : super.noSuchMethod(invocation);
}

class _Renderer extends IllustrationClient {
  int renders = 0;
  final entered = Completer<void>();
  Completer<void>? gate;
  @override
  Future<IllustrationBytes> generatePrepared(IllustrationConnection connection,
      Map<String, dynamic> body, {Future<void>? cancel}) async {
    renders++;
    if (!entered.isCompleted) entered.complete();
    if (gate != null) await gate!.future;
    throw const IllustrationFailure('quota');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late ImmersiveRoomRepository repo;
  late ImmersiveRoom room;
  late List<ImmersiveMessage> history;
  late RoomArtService art;
  late _Planner planner;
  late _Renderer renderer;
  late bool small;
  RoomArtService session([IllustrationClient? imageClient]) => RoomArtService(roomId:room.id,
      db:db, repository:repo, messages:()=>history, notify:(){}, secure:SecureConfig.instance,
      llm:planner, renderer:imageClient ?? renderer, isSmallForm:()=>small);
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'fixture'});
    await SecureConfig.instance.writeIllustration(const IllustrationConnection(
      baseUrl:'https://example.invalid',apiKey:'fixture',enabled:true));
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    repo = ImmersiveRoomRepository(db)..stateFence = await db.captureBrainWorkFence();
    room = await repo.createRoom(title:'房间',openingScene:'',inheritCurrentChat:false);
    history = [];
    planner = _Planner();
    renderer = _Renderer();
    small = false;
    art = session();
    await art.load();
  });
  tearDown(() async {
    art.dispose();
    await db.closeForTesting();
    FlutterSecureStorage.setMockInitialValues({});
  });
  Future<ImmersiveMessage> save(String text) async {
    final m = await repo.addMessage(roomId:room.id, role:'assistant',content:text);
    history.add(m);
    art.committed(m);
    return m;
  }
  Future<ImmersiveMessage> saveUser() async {
    final user = await repo.addMessage(
      roomId: room.id, role: 'user', content: '一起看海',
    );
    history.add(user);
    return user;
  }
  Future<void> replace(ImmersiveMessage user, ImmersiveMessage old) async {
    final fence = (await db.captureBrainWorkFence())!;
    await repo.removeLatestAssistantForRegeneration(sourceUser: user, assistantId: old.id,
        workFence: fence, expectedDraft: null);
    art.forget(old.id);
    expect(await repo.messageById(old.id), isNull);
    expect(await db.getSetting(ImmersiveRoomRepository.artPrefix(room.id) + old.id + ':'), isNull);
    expect(await db.getSetting(ImmersiveRoomRepository.mediaPrefix(room.id) + old.id + ':1'), isNull);
    await repo.addAssistantReply(roomId: room.id, sourceUser: user, content: '新正文。',
      workFence: fence, cancellation: GenerationCancellationToken());
  }
  test('off and small form do not dispatch, manual persists one plan and no image charge', () async {
    await save('第一幕');
    await art.saveSettings({'mode':'manual'});
    small = true;
    await save('第二幕');
    small = false;
    final m = await save('小鲸鱼在看海。');
    art.committed(m);
    await art.settle();
    expect(planner.inputs, hasLength(1));
    expect(renderer.renders,0);
    final batch = art.batchesFor(m.id).single;
    expect(batch['error'],isNull);
    expect(batch['scenes'], hasLength(1));
    art.dispose();
    art = session();
    await art.load();
    expect(art.batchesFor(m.id).single['scenes'], hasLength(1));
    expect(planner.inputs, hasLength(1));
    await Future.wait([art.draw(m.id,1),art.draw(m.id,1)]);
    expect(renderer.renders,1);
    final frame = art.batchesFor(m.id).single['scenes'].first;
    expect(frame['error'],contains('额度'));
    expect(frame['saved'],isNot(true));
  });
  test('global off stops early and final planning, including implicit tag translation', () async {
    await art.saveSettings({'mode':'auto', 'cuteLook':'蓝色长发'});
    await SecureConfig.instance.writeIllustration(const IllustrationConnection(
      baseUrl:'https://example.invalid',apiKey:'fixture',enabled:false));
    final chunk = ['海' * 80, '云' * 40, '雨' * 40, '最后一段'].join('\n');
    art.preview(chunk);
    await art.settle();
    final m = await save(chunk);
    await art.settle();
    expect(planner.inputs, isEmpty);
    expect(renderer.renders, 0);
    expect(art.batchesFor(m.id), isEmpty);
    expect(await db.getSetting(ImmersiveRoomRepository.artPrefix(room.id)+m.id+':'), isNull);
  });
  test('leaving during initial planning preserves both windows without replay', () async {
    await art.saveSettings({'mode':'auto'});
    planner.gate = Completer<void>();
    final chunk = ['海' * 80, '云' * 40, '雨' * 40, '最后一段'].join('\n');
    art.preview(chunk);
    await planner.entered.future.timeout(const Duration(seconds:5));
    final m = await save(chunk);
    await art.flushWrites().timeout(const Duration(seconds:5));
    art.dispose();
    planner.gate!.complete();
    await art.settle();
    art = session();
    await art.load();
    await art.settle();
    expect(art.batchesFor(m.id).map((b)=>b['start']), [1,4]);
    expect(planner.inputs, hasLength(1));
    expect(renderer.renders, 0);
    await Future.wait([art.retry(m.id,1), art.retry(m.id,1)]);
    await art.settle();
    expect(planner.inputs, hasLength(2));
    expect(art.batchesFor(m.id).first['scenes'], hasLength(1));
    expect(renderer.renders, 0);
  });
  test('leaving during drawing warns on resume and requires explicit resubmission', () async {
    await art.saveSettings({'mode':'auto'});
    renderer.gate = Completer<void>();
    final m = await save('午后海边。');
    await renderer.entered.future.timeout(const Duration(seconds:5));
    art.dispose();
    renderer.gate!.complete();
    await art.settle();
    art = session();
    await art.load();
    await art.settle();
    ArtMap scene() => art.batchesFor(m.id).single['scenes'].single as ArtMap;
    expect(scene()['unconfirmed'], isTrue);
    expect(renderer.renders, 1);
    await art.draw(m.id,1);
    expect(renderer.renders, 2);
    expect(scene()['error'], contains('额度'));
    expect(scene()['unconfirmed'], isNull);
  });
  test('automatic pictures are gated on final text; exact windows, no replay after restart', () async {
    await art.saveSettings({'mode':'auto'});
    final chunk = ['海' * 80, '云' * 40, '雨' * 40,'这一段还在生成'].join('\n');
    art.preview(chunk);
    await art.settle();
    expect(planner.inputs, hasLength(1));
    expect(renderer.renders,0);
    final m = await save(chunk);
    await art.settle();
    expect(planner.inputs.map((input)=>input['start']),[1,4]);
    expect(renderer.renders,2);
    expect(art.batchesFor(m.id), hasLength(2));
    art.dispose();
    art = session();
    await art.load();
    await art.settle();
    expect(renderer.renders,2);
    expect(RoomArtService.finalLimit(['鲸'*549],1),1);
    expect(RoomArtService.finalLimit(['鲸'*550],1),2);
    expect(RoomArtService.readyForPreview(['鲸'*78,'鱼'*80,'雨']),isFalse);
  });
  test('unchosen scene carries clothing; room removal releases plans and media owners', () async {
    await art.saveSettings({'mode':'manual'});
    planner.empty = true;
    await save('她穿上了蓝色大衣。');
    await art.settle();
    planner.empty = false;
    final m = await save('她来到门口。');
    await art.settle();
    expect(planner.inputs.last['people'].first['startingOutfit'], ['blue coat']);
    final meta = ImmersiveRoomRepository.artPrefix(room.id) + m.id + ':';
    final owner = ImmersiveRoomRepository.mediaPrefix(room.id) + m.id + ':1';
    expect(await db.getSetting(meta),isNotEmpty);
    await db.setSetting(owner,'media');
    await repo.deleteRoom(room.id);
    expect(await db.getSetting(meta),isNull);
    expect(await db.getSetting(owner),isNull);
  });
  test('PNG persists privately, survives a failed redraw and is released on reroll', () async {
    final paths = PathProviderPlatform.instance;
    final dir = await Directory.systemTemp.createTemp('room-art-');
    PathProviderPlatform.instance = _Paths(dir.path);
    addTearDown(() async {
      PathProviderPlatform.instance = paths;
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAK0lEQVR42u3NQQEA'
      'QAQAMC6hYNJJdCX4bQWW1ROXXhwTCAQCgUAgEAgEWz7rPQHu8hmbmAAAAABJRU5ErkJggg==',
    );
    final blobId = sha256.convert(png).toString();
    final requests = <http.Request>[];
    final client = IllustrationClient(clientFactory: () => MockClient((request) async {
      requests.add(request);
      return requests.length == 1
          ? http.Response.bytes(png, 200, headers: {'content-type': 'image/png'})
          : http.Response('quota', 429);
    }));
    art.dispose();
    art = session(client);
    await art.load();
    await art.saveSettings({'mode': 'auto'});
    final user = await saveUser();
    final message = await save('她走到了沙滩上。');
    await art.settle();
    final meta = ImmersiveRoomRepository.artPrefix(room.id) + message.id + ':';
    final owner = ImmersiveRoomRepository.mediaPrefix(room.id) + message.id + ':1';
    ArtMap scene() => art.batchesFor(message.id).single['scenes'].single as ArtMap;
    expect(requests.single.url.path, '/ai/generate-image');
    expect(requests.single.method, 'POST');
    expect(scene()['saved'], isTrue, reason: scene()['error']?.toString());
    expect(scene()['lastRequest'], jsonDecode(requests.single.body));
    expect(await db.getSetting(owner), blobId);
    expect(await db.getSetting(meta), isNot(contains('fixture')));
    expect(await art.image(message.id, 1), orderedEquals(png));
    expect(await db.allMessageAttachments(), isEmpty);
    expect(await db.companionAlbumItems(), isEmpty);
    expect(await db.removeUnreferencedMediaBlob(blobId), isNull);

    art.dispose();
    art = session(client);
    await art.load();
    await art.settle();
    expect(requests, hasLength(1));
    expect(planner.inputs, hasLength(1));
    expect(scene()['revision'], 1);
    expect(await art.image(message.id, 1), orderedEquals(png));
    await art.draw(message.id, 1);
    expect(requests, hasLength(2));
    expect(scene()['error'], contains('额度'));
    expect(scene()['revision'], 1);
    expect(scene()['saved'], isTrue);
    expect(scene()['lastRequest'], jsonDecode(requests.first.body));
    expect(await art.image(message.id, 1), orderedEquals(png));

    await replace(user, message);
    expect(await db.getSetting(meta), isNull);
    expect(await db.getSetting(owner), isNull);
    expect(await art.image(message.id, 1), isNull);
    expect((await db.removeUnreferencedMediaBlob(blobId))?.id, blobId);
  });
  test('cancelled planning cannot attach a late image to a new response', () async {
    await art.saveSettings({'mode':'auto'});
    planner.gate = Completer<void>();
    art.preview(['一'*80,'二'*40,'三'*40,'尾段'].join('\n'));
    art.discardDraft();
    planner.gate!.complete();
    await art.settle();
    expect(renderer.renders,0);
    final user = await saveUser();
    final m = await save('她点了点头。');
    await art.settle();
    expect(renderer.renders,1);
    await replace(user, m);
    expect(await db.getSetting(ImmersiveRoomRepository.artPrefix(room.id)+m.id+':'),isNull);
  });
}
