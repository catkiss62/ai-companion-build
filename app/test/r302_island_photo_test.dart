import 'package:ai_companion_localfirst/core/agent/dsh_app_tools.dart';
import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'package:ai_companion_localfirst/core/agent/island_photo_question.dart';
import 'package:ai_companion_localfirst/core/agent/island_private_agent.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_photo_library.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _ask = '鱼缸岛昨晚那张合照，你看看背景是什么';
const _withoutRating = '$_ask，不要评分';

IslandPhotoQuestion? _decide(String input, {bool? view, bool fresh = false}) => IslandPhotoQuestion.detect(
  DshOwner.parse(input),
  recentPhotoId: 'sent',
  hasNewImage: fresh,
  inIslandThread: true,
  view: view,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final now = DateTime.utc(2026, 12, 16, 2);

  test('查看背景和给星相互独立，轻量判断缺失也能按原话选图', () {
    for (final input in [
      _ask,
      _withoutRating,
      '不要打分，$_ask',
      '鱼缸岛昨晚那张合照，别给它打五星，你看看背景是什么',
      '$_ask，不用评价，也别转发给我',
    ]) {
      for (final view in <bool?>[null, true]) {
        final q = _decide(input, view: view);
        expect(q, isNotNull, reason: input);
        expect(q!.inspect, isTrue);
        expect(q.send, isFalse, reason: input);
        expect(q.fromChat, isFalse);
        expect(q.messageId, isNull);
      }
    }
    // Keep semantic evidence usable for a detail outside the fast vocabulary.
    expect(_decide('鱼缸岛昨晚那张合照，左边那位在比耶吗？不要评分', view: true)?.inspect, isTrue);
    expect(_decide('瞧瞧鱼缸岛昨晚那张合照，不要评分', view: true)?.inspect, isTrue);
    expect(_decide(_withoutRating, view: false), isNull);
    expect(_decide(_withoutRating, view: true, fresh: true), isNull);
  });

  test('保留实际选片条件，不能用相邻的聊天图或改写后的日期取代昨晚', () {
    Map shot(int hour) => {
      'kind': 'photo',
      'what': '普通照（合影）',
      'with': ['阿晴'],
      'ts': DateTime.utc(2026, 12, 15, hour).millisecondsSinceEpoch ~/ 1000,
    };
    final night = shot(14);
    final shots = [shot(16), night, shot(9)];
    final owner = DshOwner.parse(_withoutRating);
    Map? pick(String query) =>
        IslandPhotoLibrary.selectForVision(shots, query, owner.albumRequest, reference: now);
    expect(pick(''), same(night));
    expect(pick('今天的照片'), isNull);
    expect(_decide('不要评分，你刚发的那张合照里有谁？')?.messageId, 'sent');
    // A quoted name cannot be discarded like an unquoted instruction.
    expect(_decide('「不要评分」，你刚发的那张合照里有谁？')?.fromChat, isFalse);
    expect(_decide('你刚发的那张合照里有谁？不要评分')?.send, isFalse);
  });

  test('只谈打分、拒看及转述都不能凭轻量判断读图', () {
    for (final input in [
      '鱼缸岛这张照片打五星',
      '鱼缸岛这张照片打5分',
      '鱼缸岛昨晚那张合照，不要评分',
      '鱼缸岛这张照片不要评价',
      '鱼缸岛这张照片评分是多少',
      '鱼缸岛昨晚那张合照，不要再评分了',
      '鱼缸岛那张合照，先不要再看原图，不要评分',
      '鱼缸岛那张合照，先不看图，背景等会再说',
      '鱼缸岛，给海螺发私信说「看看昨晚那张合照，不要评分」',
    ]) {
      expect(_decide(input, view: true), isNull, reason: input);
      expect(_decide(input), isNull, reason: input);
    }
  });

  test('拒评仍可明确索要原图，拒绝识图保留聊天原件指向', () {
    final both = _decide('$_withoutRating，发给我')!;
    expect(both.inspect, isTrue);
    expect(both.send, isTrue);
    expect(both.fromChat, isFalse);
    expect(_decide('鱼缸岛那张合照，不转发给我，只看看背景')?.send, isFalse);
    final posted = _decide('把刚才那张照片再发我，不要识图，不用打分', view: true)!;
    expect(posted.inspect, isFalse);
    expect(posted.send, isTrue);
    expect(posted.messageId, 'sent');
  });

  group('主聊私有岛照', () {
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

    for (final available in [true, false]) {
      test('只读取指定照片一次，缺图时保留缺失回执，原图可用 $available', () async {
        var reads = 0;
        final session = IslandPrivateAgent(
          service: service,
          owner: DshOwner.parse(_withoutRating),
          user: _withoutRating,
          recent: const [],
          messageId: 'owner',
          messageAt: now,
          allowWrites: true,
          cancelled: () async => false,
          attach: (_) async => fail('未授权发图'),
          photoQuestion: _decide(_withoutRating, view: true),
          readPhoto: (nonce, q, query, stopped) async {
            reads++;
            expect(q.inspect, isTrue);
            expect(q.fromChat, isFalse);
            expect(q.send, isFalse);
            if (!available) throw const IslandError('昨晚有多张，请再指定哪张。', code: 'photo_selection');
            return '远处有座灯塔';
          },
        );
        final response = await session.run(
          rounds: 2,
          calls: 2,
          plan: (_, _) async => fail('查看现有原图不应调度其他工具'),
          execute: (_, _) async => fail('不允许写入'),
        );
        expect(reads, 1);
        final facts = await session.expressionForChat(response!);
        expect(facts, contains(available ? '远处有座灯塔' : '昨晚有多张'));
        expect(session.ungrounded('照片已经发给你了。'), isTrue);
      });
    }

    test('即便允许岛内行动也不能重放被拒绝的发图或评星', () async {
      DshAppTools tools(String input) => DshAppTools(
        service: service,
        owner: DshOwner.parse(input),
        nonce: 'n',
        messageId: 'm',
        at: now,
        stopped: () async => false,
        recent: const [],
        attach: (_) async => fail('未授权发图'),
        photoQuestion: _decide(input, view: true),
        readPhoto: (_, _, _, _) async => '蓝天',
      );
      for (final input in [_withoutRating, '$_ask，不要转发给我，也别打分']) {
        final local = tools(input);
        expect(local.contains('app_island_look'), isTrue);
        for (final id in ['app_island_rate_photo', 'app_island_attach']) {
          expect(local.contains(id), isFalse);
          final result = await local.run(id, {'query': '最新', 'score': 5}, true);
          expect(result['status'], isNot('succeeded'));
        }
        expect(local.hasPhoto, isFalse);
      }
      final rating = tools('鱼缸岛这张照片打五星');
      expect(rating.contains('app_island_rate_photo'), isTrue);
      expect(rating.contains('app_island_look'), isFalse);
    });
  });
}
