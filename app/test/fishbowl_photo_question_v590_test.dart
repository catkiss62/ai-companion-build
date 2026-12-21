import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'package:ai_companion_localfirst/core/agent/dsh_app_tools.dart';
import 'package:ai_companion_localfirst/core/agent/island_photo_question.dart';
import 'package:ai_companion_localfirst/core/agent/island_private_agent.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/message_attachment.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final now = DateTime(2026, 12, 16, 15);
  IslandPhotoQuestion? question(
    String input, {
    String? id = 'last_image',
    bool newImage = false,
  }) => IslandPhotoQuestion.detect(
    DshOwner.parse(input),
    recentPhotoId: id,
    hasNewImage: newImage,
    inIslandThread: false,
  );
  test(
    'anaphora uses the last posted chat attachment rather than album order',
    () {
      for (final text in [
        '刚才你发的那张照片里有什么？',
        '你刚刚分享的照片里穿的什么',
        '你发给我的那张图里有什么',
        '这张图好看吗',
        '哈哈，你看看这张图，中间那条小鱼在笑',
        '这张照片怎么样',
        '你刚分享的那张照片怎么样',
        '你刚发给我那张照片里是什么',
        '看看你刚发的那张照片',
      ]) {
        final q = question(text)!;
        expect(q.inspect, isTrue);
        expect(q.messageId, 'last_image');
        expect(q.send, isFalse);
      }
      expect(question('这张图片有什么', id: null), isNull);
      expect(question('这张图片有什么', newImage: true), isNull);
      expect(
        IslandPhotoQuestion.isIslandImage(
          'assistant_album_image:island-photo-${'a' * 64}',
        ),
        isTrue,
      );
      expect(
        IslandPhotoQuestion.isIslandImage('assistant_album_image:favorite'),
        isFalse,
      );
    },
  );
  test('only an unnamed pointer follows the posted attachment on a resend', () {
    for (final text in [
      '把刚才那张照片发给我',
      '你能不能把刚才那张照片再发给我',
      '你刚才分享的那张照片再发一次',
      '鱼缸岛再发一下你刚发的照片',
      '刚才那张再发我',
    ]) {
      final q = question(text)!;
      expect(q.messageId, 'last_image', reason: text);
      expect(q.send, isTrue);
      expect(q.inspect, isFalse);
    }
    expect(question('你看一下这张照片里有什么')!.messageId, 'last_image');
    expect(question('你刚发的那张照片是港口吗？')!.messageId, 'last_image');
    expect(question('你刚才发的花园那张照片里有什么')!.fromChat, isFalse);
    expect(question('把刚才那张港口照片发给我')!.fromChat, isFalse);
    expect(question('你刚刚发的那张照片再发我', newImage: true), isNull);
    expect(question('刚才那张再发我', id: null), isNull);
  });
  test(
    'album filters take priority. A resend, creation or rating alone never triggers vision',
    () {
      for (final text in [
        '鱼缸岛你看看第二张照片里有什么',
        '港口那张照片里有什么',
        '鱼缸岛那张港口照片里有什么',
        '鱼缸岛相册里和阿晴的合照好看吗',
        '鱼缸岛港口那张照片，图里是什么',
        '你看看鱼缸岛相册里最新的照片',
        '鱼缸岛 al_0000000000000001 里有什么',
      ]) {
        final q = question(text)!;
        expect(q.inspect, isTrue);
        expect(q.fromChat, isFalse);
      }
      for (final text in [
        '把鱼缸岛最近的照片发给我看看',
        '鱼缸岛拍张照片',
        'QQ 群里这张照片里有什么',
        '鱼缸岛这张照片打五星',
        '鱼缸岛别看照片',
        '鱼缸岛去书店',
      ]) {
        expect(question(text), isNull);
      }
    },
  );

  test(
    'listing an album stays a normal island task. Recent island photos can anchor an ordinal',
    () {
      expect(question('鱼缸岛相册里有什么照片'), isNull);
      expect(question('你看看鱼缸岛里照片列表'), isNull);
      expect(question('你觉得这张卡片怎么样'), isNull);
      expect(question('第二张照片里有什么')!.fromChat, isFalse);
      expect(question('第二张照片里有什么', id: null), isNull);
    },
  );

  test(
    'an intervening non-island photo takes precedence over an older island topic',
    () {
      expect(
        IslandPhotoQuestion.detect(
          DshOwner.parse('图里是什么'),
          recentPhotoId: null,
          hasNewImage: false,
          hasOtherRecentImage: true,
          inIslandThread: true,
        ),
        isNull,
      );
      expect(question('鱼缸岛相册里有什么'), isNull);
    },
  );

  test('only island candidates can receive optional visual advice', () {
    bool eligible(String input, {String? recent, bool thread = false,
        bool fresh = false, bool other = false}) => IslandPhotoQuestion.candidate(
        DshOwner.parse(input), hasNewImage: fresh, hasOtherRecentImage: other,
        recentPhotoId: recent, inIslandThread: thread);
    expect(eligible('今天吃什么', thread: true), isFalse);
    expect(eligible('看看照片'), isFalse);
    expect(eligible('鱼缸岛地图里有什么？', recent: 'photo'), isFalse);
    expect(eligible('看看这张地图', thread: true), isFalse);
    expect(eligible('鱼缸岛相册里的照片'), isTrue);
    expect(eligible('你看看这张图', recent: 'photo'), isTrue);
    expect(eligible('看看这张图', thread: true, other: true), isFalse);
    expect(eligible('我刚才发的照片', thread: true), isFalse);
    expect(eligible('看看昨天拍的照片', thread: true), isTrue);
    expect(eligible('看看这张图', recent: 'photo', fresh: true), isFalse);
    IslandPhotoQuestion? advised(String input, String hint) =>
        IslandPhotoQuestion.detect(DshOwner.parse(input), recentPhotoId: 'photo',
            hasNewImage: false, inIslandThread: true, hint: hint);
    expect(advised('这张图呢？', 'chat')!.inspect, isTrue);
    expect(advised('相册里昨天拍的照片呢？', 'album')!.fromChat, isFalse);
    expect(advised('这张照片不错', 'none'), isNull);
    expect(advised('昨天拍的照片呢？', 'info'), isNull);
    expect(advised('不用识别这张照片', 'chat'), isNull);
    expect(advised('相册里有什么照片', 'album'), isNull);
    expect(advised('哈哈，你看看这张图', 'send')!.send, isFalse);
    expect(advised('看看第二张照片', 'chat')!.fromChat, isFalse);
  });

  test('island and photo wording only admits a candidate, not an automatic read', () {
    IslandPhotoQuestion? decide(String text, {bool? view, String? id, String? hint}) =>
        IslandPhotoQuestion.detect(DshOwner.parse(text), recentPhotoId: id,
            hasNewImage: false, inIslandThread: false, view: view, hint: hint);
    for (final text in ['岛里的相片呢', '今天还在岛上合影了啊？', '看看岛上的图', '小岛那张同框照']) {
      expect(IslandPhotoQuestion.candidate(DshOwner.parse(text), recentPhotoId: null,
          hasNewImage: false, hasOtherRecentImage: false, inIslandThread: false),
          isTrue, reason: text);
    }
    expect(decide('今天还在岛上合影了啊？', hint: 'album'), isNull);
    expect(decide('你今天还在岛上合影了啊？', view: false, hint: 'album'), isNull);
    expect(decide('你还记得岛上那次合照是什么时候吗？', view: false), isNull);
    expect(decide('岛上的合照呢', view: true)!.fromChat, isFalse);
    expect(decide('岛上和阿晴的合照里还有谁？', id: 'other', view: true,
        hint: 'chat')!.fromChat, isFalse);
    expect(decide('你看看和阿晴的合照', id: 'other')!.inspect, isTrue);
    expect(decide('这张合照好看吗', id: 'shared', view: false), isNull);
    expect(decide('不用看这张岛照', id: 'shared', view: true), isNull);
    expect(decide('岛上照片列表', view: true), isNull);
    expect(decide('你刚发的照片再发我', id: 'shared', view: false)!.send, isTrue);
    expect(decide('这张图如何', id: 'shared', view: true)!.send, isFalse);
    const sent = '你刚才给我发的那张合照里有谁？';
    expect(decide(sent, id: 'shared', view: true)!.send, isFalse);
    expect(decide(sent, id: 'shared', view: false), isNull);
    expect(decide('我刚才发给你的照片里有谁？', id: 'shared', view: true), isNull);
  });

  test('generic pointers follow the last photo, explicit references retain the island author', () {
    final source = 'assistant_album_image:island-photo-${'b' * 64}';
    ChatMessage image(String id, String role, String origin, {int minutes = 1}) {
      final at = now.subtract(Duration(minutes: minutes));
      return ChatMessage(id: id, role: role, content: '', createdAt: at,
        attachments: [MessageAttachment(id: 'a-$id', messageId: id, kind: 'image',
          originalPath: '', thumbnailPath: '', mimeType: 'image/jpeg', byteSize: 20,
          width: 1, height: 1, source: origin, createdAt: at)]);
    }
    final posted = image('posted', 'assistant', source, minutes: 2);
    final upload = image('upload', 'user', 'camera');
    final later = image('new', 'assistant', 'gallery');
    final sticker = image('sticker', 'user', 'sticker:smile');
    expect(sticker.attachments.any(IslandPhotoQuestion.isPhoto), isFalse);
    expect(upload.attachments.any(IslandPhotoQuestion.isPhoto), isTrue);
    String? target(String input, List<ChatMessage> history) {
      final match = IslandPhotoQuestion.recentPhoto(history, now, input);
      return IslandPhotoQuestion.detect(DshOwner.parse(input), recentPhotoId: match.id,
          hasOtherRecentImage: match.other, hasNewImage: false, view: true,
          inIslandThread: true)?.messageId;
    }
    expect(target('这张图里有什么', [posted]), 'posted');
    expect(target('这张图里有什么', [sticker, posted]), 'posted');
    expect(target('这张图里有什么', [upload, posted]), isNull);
    expect(target('你刚发的那张合影里有谁', [upload, posted]), 'posted');
    expect(target('你刚才给我发的那张合照里有谁？', [upload, posted]), 'posted');
    expect(target('你刚发的那张合影里有谁', [later, posted]), isNull);
    expect(target('你刚发的岛照里有谁', [upload, posted]), 'posted');
    expect(target('你之前发的岛上的合照里有谁', [later, posted]), 'posted');
    expect(target('看看昨天的岛照', [upload, posted]), isNull);
    expect(target('这张图里有什么', [image('old', 'assistant', source, minutes: 121)]), isNull);
  });

  late IslandService service;
  setUp(() async {
    final sql = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 13,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    addTearDown(sql.close);
    final store = IslandStore(open: () async => sql);
    await store.save('me', {'id': 'me', 'name': '小蓝'}, now);
    await store.setEnabled('me', true);
    service = IslandService(
      store: store,
      client: IslandClient(),
      clock: () => now,
      readCredential: () async => '{"id":"me","nonce":"n","token":"offline"}',
      writeCredential: (_) async {},
      eraseCredential: () async {},
    );
  });
  test(
    'direct inspection reaches the private answer with no publish, catalog or second request',
    () async {
      const input = '你刚才发给我的那张照片里有什么？';
      var reads = 0;
      final session = IslandPrivateAgent(
        service: service,
        owner: DshOwner.parse(input),
        user: input,
        recent: const [],
        messageId: 'turn',
        messageAt: now,
        allowWrites: false,
        cancelled: () async => false,
        attach: (_) async => fail('unexpected attachment'),
        photoQuestion: question(input),
        readPhoto: (nonce, q, query, stopped) async {
          reads++;
          expect(q.messageId, 'last_image');
          expect(await stopped(), isFalse);
          return '海边有两棵树';
        },
      );
      final facts = await session.run(
        rounds: 2,
        calls: 2,
        plan: (_, __) async => throw StateError('unnecessary tool request'),
        execute: (_, __) async => throw StateError('unnecessary action'),
      );
      expect(reads, 1);
      expect(await session.expressionForChat(facts!), contains('海边有两棵树'));
      expect(session.ungrounded('照片已经发给你了。'), isTrue);
    },
  );

  test('R08 private inspection cannot be turned into an attachment by a tool call', () async {
    DshAppTools tools(String text, IslandPhotoQuestion? decision) => DshAppTools(
      service: service, owner: DshOwner.parse(text), nonce: 'n', messageId: 'm',
      at: now, stopped: () async => false, recent: const [],
      attach: (_) async => fail('unexpected attachment'), photoQuestion: decision,
      readPhoto: (_, q, query, stopped) async => '海边有两棵树',
    );
    for (final ending in ['别给我发', '先别给我发', '不要发给我', '不用再给我传', '不必分享给我']) {
      final input = '鱼缸岛相册里的那张照片，你看看就行，$ending';
      final decision = question(input)!;
      expect(decision.inspect, isTrue);
      expect(decision.send, isFalse);
      expect(tools(input, decision).contains('app_island_look'), isTrue);
      // No vision selection, stale positive selection, or a direct tool replay.
      for (final q in [decision, null, question('把刚才那张照片发给我')]) {
        final local = tools(input, q);
        expect(local.contains('app_island_attach'), isFalse);
        final result = await local.run('app_island_attach', {'query': '最新的'}, true);
        expect(result['status'], 'blocked');
      }
      expect(tools('鱼缸岛最新照片，$ending', null).contains('app_island_attach'), isFalse);
    }
    const allowed = '把刚才那张照片发给我';
    expect(tools(allowed, question(allowed)).contains('app_island_attach'), isTrue);
  });

  test(
    'optional lookup is turn-local and a failure is never an invented caption',
    () async {
      const input = '鱼缸岛相册里第二张照片是什么样？';
      var reads = 0;
      final local = DshAppTools(
        service: service,
        owner: DshOwner.parse(input),
        nonce: 'n',
        messageId: 'm',
        at: now,
        stopped: () async => false,
        attach: (_) async => fail('unexpected send'),
        recent: const [],
        photoQuestion: question(input),
        readPhoto: (_, q, query, stopped) async {
          expect(q.fromChat, isFalse);
          reads++;
          throw StateError('private local path');
        },
      );
      expect(local.contains('app_island_attach'), isFalse);
      expect(local.contains('app_island_look'), isTrue);
      for (final _ in [1, 2]) {
        final result = await local.run('app_island_look', {
          'query': '第二张',
        }, false);
        expect(result['status'], 'no_result');
        expect(result['text'], isNot(contains('private local path')));
      }
      expect(reads, 1);
      expect(local.hasPhoto, isFalse);
    },
  );
}
