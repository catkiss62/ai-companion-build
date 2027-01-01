import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/memory/valley_memory_origin.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/world_book_turn_context.dart';
import 'package:ai_companion_localfirst/core/valley/valley_view_query.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'r2998_valley_frame_test.dart' show ShareFrameDevice;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late ShareFrameDevice d;
  final user = ChatMessage(id:'question',role:'user',content:'回看拉拉米山谷里那条龙的画面',
      createdAt:DateTime(2027,1,1,14));

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    d = ShareFrameDevice();
    await d.init(db);
  });
  tearDown(() async {
    await d.close();
    await db.closeForTesting();
  });

  test('replay-only answer keeps its source without swallowing an independent sentence', () async {
    final episode = d.book.episodes.first;
    await d.book.look(episode,2,requestId:user.id,focus:'看看那里');
    const scene = '那条黑曜海龙卧在石头上';
    const personal = '现实里我更喜欢下雨天';
    const answer = '$scene。$personal。';
    final raw = ValleyViewQuery.attach('',d.session,user,'a',answer);
    final context = WorldBookTurnContext.decode(raw);
    expect(context.valleyFacts,hasLength(1));
    expect(context.valleyCast,isFalse);
    expect(ValleyMemoryOrigin.original(scene,raw),isTrue);
    expect(ValleyMemoryOrigin.original(personal,raw),isFalse);
    final excerpt = ValleyMemoryOrigin.ordinaryExcerpt(answer,raw,
        matchesTopic:(s) => s.contains('下雨天'));
    expect(excerpt,contains(personal));
    expect(excerpt,isNot(contains('海龙')));
    expect(ValleyMemoryOrigin.verifiedQuote(answer,'',personal,
        cast:false,facts:context.valleyFacts),isFalse);
    expect(ValleyMemoryOrigin.verifiedQuote(answer,'',scene,
        cast:false,facts:context.valleyFacts),isTrue);
    expect(jsonDecode(raw)['valley_view_v1']['view'],'replay');
    for (final value in ['海龙','一片蓝色',episode.event,d.digest,d.grant]) {
      expect(raw,isNot(contains(value)));
    }
  });

  test('saved-view details, cast and separate life record preserve each other', () async {
    d.view.fallback = true;
    await d.session.look('scene',requestId:user.id,focus:'紫色花朵');
    const scene = '左上有一片蓝色';
    const harvest = '草莓入库了';
    const fish = '鲫鱼呀';
    const answer = '$scene，$harvest，$fish。现实里我也喜欢草莓。';
    final previous = const WorldBookTurnContext().encode(
        verifiedValleyCast:true,verifiedClause:ValleyMemoryOrigin.answerClause(answer,'鲫鱼'),
        verifiedFacts:ValleyMemoryOrigin.factClauses(answer,[harvest]));
    final map = jsonDecode(previous) as Map<String,dynamic>;
    map['notebook'] = 'prior';
    final raw = ValleyViewQuery.attach(jsonEncode(map),d.session,user,'a',answer);
    final context = WorldBookTurnContext.decode(raw);
    expect(context.valleyCast,isTrue);
    expect(context.valleyFacts,hasLength(2));
    for (final part in [scene,harvest,fish]) {
      expect(ValleyMemoryOrigin.original(part,raw),isTrue,reason:part);
    }
    expect(ValleyMemoryOrigin.original('现实里我也喜欢草莓',raw),isFalse);
    expect(jsonDecode(raw)['notebook'],'prior');
    expect(jsonDecode(raw)['valley_view_v1']['view'],'map');
    expect(raw,isNot(contains(scene)));
    // The focus and the generic explanatory text are not observations.
    const unrelated = '紫色花朵很好看。未取得对应风景。';
    final other = ValleyViewQuery.attach('',d.session,user,'b',unrelated);
    expect(WorldBookTurnContext.decode(other).valleyFacts,isEmpty);
  });

  test('opening a catalogue, failed recognition and duplicate requests supply no evidence', () async {
    const answer = '那条黑曜海龙好大。';
    expect(ValleyViewQuery.attach('',d.session,user,'a',answer),isEmpty);
    d.noAnswer = true;
    for (var i=0; i<2; i++) {
      await d.book.look(d.book.episodes.first,1,requestId:user.id,focus:'看看');
      expect(d.session.seen,isFalse);
      expect(d.session.viewDetails,isEmpty);
      expect(ValleyViewQuery.attach('',d.session,user,'a',answer),isEmpty);
    }
  });

  test('a short overlap cannot turn a real preference into a game observation', () async {
    await d.session.look('map',requestId:user.id,focus:'布局');
    const scene = '左上有一片蓝色';
    const personal = '我喜欢蓝色衣服';
    const answer = '$scene，$personal。';
    final raw = ValleyViewQuery.attach('',d.session,user,'a',answer);
    expect(ValleyMemoryOrigin.original(scene,raw),isTrue);
    expect(ValleyMemoryOrigin.original(personal,raw),isFalse);
    final excerpt = ValleyMemoryOrigin.ordinaryExcerpt(answer,raw,
        matchesTopic:(s) => s.contains('衣服'));
    expect(excerpt,contains(personal));
    expect(excerpt,isNot(contains(scene)));
    final roleplay = const WorldBookTurnContext(roleplaySessionId:'r').encode();
    expect(ValleyViewQuery.attach(roleplay,d.session,user,'a',answer),roleplay);
  });

  test('only a shared frame extends the selected episode with matching visual clauses', () async {
    final episode = d.book.episodes.first;
    final frame = await d.book.shareFrame(episode,2,requestId:'share',focus:'看看那里');
    const encounter = '远处是黑曜海龙';
    const detail = '左上有一片蓝色';
    const other = '我也喜欢蓝色衣服';
    const answer = '$encounter，$detail。$other。';
    final facts = [episode.labelWithPlace];
    final textOnly = ValleyMemoryOrigin.factClauses(answer,facts);
    final shared = ValleyMemoryOrigin.factClauses(answer,facts,pictureDescription:frame.description);
    expect(ValleyMemoryOrigin.factDetail(encounter,textOnly),isTrue);
    expect(ValleyMemoryOrigin.factDetail(detail,textOnly),isFalse);
    expect(ValleyMemoryOrigin.factDetail(encounter,shared),isTrue);
    expect(ValleyMemoryOrigin.factDetail(detail,shared),isTrue);
    expect(ValleyMemoryOrigin.factDetail(other,shared),isFalse);
    expect(shared,hasLength(2));
    expect(shared,everyElement(matches(RegExp(r'^[a-f0-9]{64}$'))));
  });
}
